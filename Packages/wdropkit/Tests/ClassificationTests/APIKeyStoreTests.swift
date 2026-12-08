import Foundation
import Testing

@testable import Classification

/// JV-02：API Key 保存在钥匙串中。使用单独的服务名，测试结束后删除，不碰真实的条目。
struct APIKeyStoreTests {
    private let store = APIKeyStore(service: "com.yepyeel.wdrop.tests.\(UUID().uuidString)")

    @Test func savesReplacesAndDeletesPerProvider() throws {
        defer {
            for provider in DecisionProvider.allCases { try? store.delete(for: provider) }
        }
        #expect(store.key(for: .typeSafe) == nil)

        try store.save("ts-first", for: .typeSafe)
        try store.save("ts-second", for: .typeSafe)
        try store.save("sk-openai", for: .openAI)

        #expect(store.key(for: .typeSafe) == "ts-second")
        #expect(store.key(for: .openAI) == "sk-openai")
        try store.delete(for: .typeSafe)
        #expect(store.key(for: .typeSafe) == nil)
        #expect(store.key(for: .openAI) == "sk-openai")
    }

    @Test func onlyTheLastFourCharactersAreShown() {
        #expect("sk-abcdefgh1234".maskedAPIKey == "••••1234")
        #expect("abc".maskedAPIKey == "•••")
    }
}
