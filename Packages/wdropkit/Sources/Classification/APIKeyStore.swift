import Core
import Foundation
import Security

/// JV-02：API Key 只保存在钥匙串中，不写入设置文件，也不写入日志。每个分类服务和通用模型服务一个。
public struct APIKeyStore: Sendable {
    public struct KeychainError: Error, Equatable {
        public let status: OSStatus
    }

    public let service: String

    /// `service` 只在测试中替换，不碰真实的条目。
    /// 服务名默认带上当前构建的 Bundle ID：开发版和测试版不读写正式版的 API Key（D-69）。
    public init(service: String = "\(AppIdentity.bundleID).classification") {
        self.service = service
    }

    public func key(for provider: DecisionProvider) -> String? { key(account: provider.rawValue) }
    public func key(forGeneralModel provider: GeneralModelProvider) -> String? {
        key(account: provider.keychainAccount)
    }

    public func save(_ key: String, for provider: DecisionProvider) throws {
        try save(key, account: provider.rawValue)
    }

    public func save(_ key: String, forGeneralModel provider: GeneralModelProvider) throws {
        try save(key, account: provider.keychainAccount)
    }

    public func delete(for provider: DecisionProvider) throws { try delete(account: provider.rawValue) }
    public func delete(forGeneralModel provider: GeneralModelProvider) throws {
        try delete(account: provider.keychainAccount)
    }

    private func key(account: String) -> String? {
        var query = baseQuery(for: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func save(_ key: String, account: String) throws {
        let data = Data(key.utf8)
        let status = SecItemUpdate(
            baseQuery(for: account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = baseQuery(for: account)
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = "wdrop classification API key"
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw KeychainError(status: added) }
        } else if status != errSecSuccess {
            throw KeychainError(status: status)
        }
    }

    private func delete(account: String) throws {
        let status = SecItemDelete(baseQuery(for: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }

    private func baseQuery(for account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

extension String {
    /// JV-02：界面只显示 API Key 的末 4 位。
    public var maskedAPIKey: String {
        count <= 4 ? String(repeating: "•", count: count) : "••••" + suffix(4)
    }
}
