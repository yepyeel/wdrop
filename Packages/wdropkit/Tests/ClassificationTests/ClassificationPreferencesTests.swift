import Core
import Foundation
import Testing

@testable import Classification

struct ClassificationPreferencesTests {
    private let suite = "wdrop-classification-settings-\(UUID())"

    @Test func switchingServicesRetainsBothConfigurationsAfterRestart() throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        Preferences.registerDefaults(in: defaults)
        let preferences = ClassificationPreferences(defaults: defaults)
        let azure = ClassificationPreferences.Settings(
            model: "my-deployment", baseURL: "https://resource.openai.azure.com/openai/v1")
        let jev = ClassificationPreferences.Settings(model: "jev-preview", baseURL: "https://jev.example.com")

        preferences.save(azure, for: .openAI)
        defaults.set(DecisionProvider.typeSafe.rawValue, forKey: Preferences.Key.classificationProvider)
        #expect(preferences.settings(for: .typeSafe) == .init())
        preferences.save(jev, for: .typeSafe)
        defaults.set(DecisionProvider.openAI.rawValue, forKey: Preferences.Key.classificationProvider)

        let reopened = ClassificationPreferences(defaults: try #require(UserDefaults(suiteName: suite)))
        #expect(reopened.settings(for: .openAI) == azure)
        #expect(reopened.settings(for: .typeSafe) == jev)
        let configuration = ClassifierConfiguration(
            provider: .openAI, apiKey: "test-only", model: reopened.settings(for: .openAI).model,
            baseURL: URL(string: reopened.settings(for: .openAI).baseURL))
        #expect(configuration.model == azure.model)
        #expect(configuration.baseURL.absoluteString == azure.baseURL)
    }

    @Test(arguments: DecisionProvider.allCases)
    func legacySettingsMigrateOnlyToTheSelectedService(provider: DecisionProvider) throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        Preferences.registerDefaults(in: defaults)
        defaults.set(provider.rawValue, forKey: Preferences.Key.classificationProvider)
        defaults.set("legacy-model", forKey: Preferences.Key.classificationModel)
        defaults.set("https://legacy.example.com", forKey: Preferences.Key.classificationBaseURL)

        let preferences = ClassificationPreferences(defaults: defaults)
        #expect(
            preferences.settings(for: provider) == .init(model: "legacy-model", baseURL: "https://legacy.example.com"))
        let other: DecisionProvider = provider == .typeSafe ? .openAI : .typeSafe
        #expect(preferences.settings(for: other) == .init())

        preferences.save(.init(), for: provider)
        defaults.set(other.rawValue, forKey: Preferences.Key.classificationProvider)
        let reopened = ClassificationPreferences(defaults: defaults)
        #expect(reopened.settings(for: provider) == .init())
        #expect(reopened.settings(for: other) == .init())
    }
}
