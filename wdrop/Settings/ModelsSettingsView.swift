import Classification
import Core
import SwiftUI

/// 设置 → 模型（D-85、D-86）：决策模型给智能分类用，通用模型给 AI 整理类目用。
/// 服务、模型、服务地址的改动在按回车或离开输入框后生效，输入到一半的值不会被拿去发请求。
struct ModelsSettingsView: View {
    let controller: ClassificationController
    var redirect: ManagementModel.SettingsRedirect? = nil
    var onReturnFromRedirect: () -> Void = {}
    var onDismissRedirect: () -> Void = {}

    var body: some View {
        SettingsForm(.models) {
            if let redirect {
                SettingsRedirectBanner(
                    redirect: redirect, onReturn: onReturnFromRedirect, onDismiss: onDismissRedirect)
            }
            DecisionModelSection(controller: controller)
            GeneralModelSection()
        }
    }
}

/// 测试连接的状态。
private enum TestState: Equatable {
    case idle, running, needsModel
    case succeeded(model: String?)
    case failed(ClassificationError)
}

/// 测试连接的结果。`isVerified` 是之前已经通过测试（JV-04）。
private struct TestResultLabel: View {
    let test: TestState
    var isVerified = false

    var body: some View {
        switch test {
        case .idle:
            if isVerified {
                Label("API key verified", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
        case .running:
            ProgressView().controlSize(.small)
        case .needsModel:
            Label("Choose a model first.", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        case .succeeded(let model):
            Label {
                if let model { Text("Connected · \(model)") } else { Text("Connected") }
            } icon: {
                Image(systemName: "checkmark.circle.fill")
            }
            .foregroundStyle(.green)
        case .failed(let error):
            Label(error.message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// API Key 一行：保存后只显示末 4 位（JV-02）。
private struct APIKeyRow<Extra: View>: View {
    let savedKey: String?
    @Binding var draftKey: String
    @Binding var isEditing: Bool
    let error: String?
    let onSave: () -> Void
    let onRemove: () -> Void
    @ViewBuilder let extra: Extra

    var body: some View {
        if let savedKey, !isEditing {
            SettingsRow("API Key", icon: "key") {
                Text(verbatim: savedKey.maskedAPIKey).monospaced().foregroundStyle(.secondary)
                Button("Change") { isEditing = true }
                Button("Remove", role: .destructive, action: onRemove)
            }
        } else {
            SettingsRow("API Key", icon: "key") {
                VStack(alignment: .trailing, spacing: 4) {
                    HStack {
                        SecureField("API Key", text: $draftKey, prompt: Text("Paste your API key"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 240)
                            .onSubmit(onSave)
                        Button("Save", action: onSave)
                            .disabled(draftKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if isEditing {
                            Button("Cancel") {
                                isEditing = false
                                draftKey = ""
                            }
                        }
                    }
                    extra
                    if let error {
                        Text(error).font(.caption).foregroundStyle(.red)
                    }
                }
            }
        }
    }
}

/// 服务地址一行：留空时使用服务的默认地址。
private struct ServerAddressRow: View {
    @Binding var draft: String
    let prompt: String
    let onCommit: () -> Void

    var body: some View {
        SettingsRow("Server Address", icon: "network") {
            TextField("Server Address", text: $draft, prompt: Text(verbatim: prompt))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 320)
                .onSubmit(onCommit)
        }
    }
}

/// 模型一行：可以手动填，也可以从服务提供的列表中选。
private struct ModelRow: View {
    @Binding var draft: String
    let prompt: String
    let models: [String]
    let canLoad: Bool
    let onCommit: () -> Void
    let onLoad: () -> Void

    var body: some View {
        SettingsRow("Model", icon: "cpu") {
            HStack {
                TextField("Model", text: $draft, prompt: Text(verbatim: prompt))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 240)
                    .onSubmit(onCommit)
                Menu("Choose") {
                    ForEach(models, id: \.self) { name in
                        Button(name) {
                            draft = name
                            onCommit()
                        }
                    }
                    if !models.isEmpty { Divider() }
                    Button(models.isEmpty ? "Load Models" : "Reload Models", action: onLoad)
                }
                .fixedSize()
                .disabled(!canLoad)
            }
        }
    }
}

// MARK: - 决策模型

/// 决策模型（PRD-03 §4、D-32）：只输出判断结果。配置变化后分类队列按新的配置重新开始。
private struct DecisionModelSection: View {
    let controller: ClassificationController

    @AppStorage(Preferences.Key.classificationProvider) private var providerName = DecisionProvider.typeSafe.rawValue
    @AppStorage(Preferences.Key.classificationKeyVerified) private var isKeyVerified = false
    @AppStorage(Preferences.Key.classificationKeyRejected) private var isKeyRejected = false

    private let preferences = ClassificationPreferences()

    @State private var savedKey: String?
    @State private var draftKey = ""
    @State private var isEditingKey = false
    @State private var keyError: String?
    @State private var draftModel = ""
    @State private var draftBaseURL = ""
    @State private var models: [String] = []
    @State private var test = TestState.idle

    private var provider: DecisionProvider { DecisionProvider(rawValue: providerName) ?? .typeSafe }

    /// JV-12：填了自己的服务地址（如 Azure OpenAI）时，官方控制台管不到这个服务，不显示入口。
    private var usesOfficialServer: Bool {
        let address = draftBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return address.isEmpty || address == provider.defaultBaseURL.absoluteString
    }

    var body: some View {
        SettingsSection("Decision Model") {
            SettingsPicker("Service", icon: "server.rack", selection: providerBinding) {
                ForEach(DecisionProvider.allCases, id: \.self) { provider in
                    Text(verbatim: provider.name).tag(provider.rawValue)
                }
            }
            ServerAddressRow(
                draft: $draftBaseURL, prompt: provider.defaultBaseURL.absoluteString, onCommit: commitBaseURL)
            APIKeyRow(
                savedKey: savedKey, draftKey: $draftKey, isEditing: $isEditingKey, error: keyError,
                onSave: saveKey, onRemove: removeKey
            ) {
                EmptyView()
            }
            ModelRow(
                draft: $draftModel, prompt: provider.defaultModel, models: models, canLoad: savedKey != nil,
                onCommit: commitModel, onLoad: loadModels)
            HStack {
                if usesOfficialServer {
                    Link("Open Console", destination: provider.consoleURL)
                }
                Spacer()
                TestResultLabel(test: test, isVerified: isKeyVerified && savedKey != nil)
                Button("Test Connection", action: runTest)
                    .disabled(savedKey == nil || test == .running)
            }
        } footer: {
            if provider == .openAI {
                Text("For Azure OpenAI, enter https://<resource>.openai.azure.com/openai/v1.")
            }
            Text(
                "Smart Categories uses it to pick a category from the list. It only returns decisions and can't write text."
            )
        }
        .onAppear(perform: reload)
        .onDisappear {
            commitModel()
            commitBaseURL()
        }
    }

    private func saveKey() {
        let key = draftKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        do {
            try controller.keyStore.save(key, for: provider)
            controller.invalidateCachedKey(for: provider)
            savedKey = key
            draftKey = ""
            isEditingKey = false
            keyError = nil
            didChangeConfiguration()
        } catch {
            keyError = String(localized: "The API key couldn't be saved to the keychain.")
        }
    }

    private func removeKey() {
        try? controller.keyStore.delete(for: provider)
        controller.invalidateCachedKey(for: provider)
        savedKey = nil
        didChangeConfiguration()
    }

    private func runTest() {
        commitModel()
        commitBaseURL()
        guard let configuration = controller.configuration(provider: provider) else { return }
        test = .running
        Task {
            switch await controller.testConnection(configuration) {
            case .success(let decision): test = .succeeded(model: decision.model)
            case .failure(let error): test = .failed(error)
            }
        }
    }

    private func loadModels() {
        commitBaseURL()
        guard let configuration = controller.configuration(provider: provider) else { return }
        Task {
            do {
                models = try await controller.models(configuration)
            } catch let error as ClassificationError {
                test = .failed(error)
            } catch {
                test = .failed(.invalidResponse)
            }
        }
    }

    private var providerBinding: Binding<String> {
        Binding {
            providerName
        } set: { name in
            guard name != providerName else { return }
            // D-32：切换前保存当前草稿，再恢复目标服务自己的模型与地址。
            preferences.save(
                .init(
                    model: draftModel.trimmingCharacters(in: .whitespacesAndNewlines),
                    baseURL: draftBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
                for: provider)
            providerName = name
            reload()
            didChangeConfiguration()
        }
    }

    private func commitModel() {
        let value = draftModel.trimmingCharacters(in: .whitespacesAndNewlines)
        var settings = preferences.settings(for: provider)
        guard value != settings.model else { return }
        settings.model = value
        preferences.save(settings, for: provider)
        didChangeConfiguration()
    }

    private func commitBaseURL() {
        let value = draftBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        var settings = preferences.settings(for: provider)
        guard value != settings.baseURL else { return }
        settings.baseURL = value
        preferences.save(settings, for: provider)
        didChangeConfiguration()
    }

    /// 服务、地址、模型或 API Key 变化后需要重新测试（JV-04）；之前被拒绝的配置可以再试。
    private func didChangeConfiguration() {
        isKeyVerified = false
        isKeyRejected = false
        test = .idle
        controller.apply()
    }

    private func reload() {
        savedKey = controller.keyStore.key(for: provider)
        let settings = preferences.settings(for: provider)
        draftModel = settings.model
        draftBaseURL = settings.baseURL
        models = []
        isEditingKey = false
        draftKey = ""
        test = .idle
    }
}

// MARK: - 通用模型

/// 通用模型（JV-13、D-85）：能生成文字，AI 整理类目用它提出新类目。这里只保存配置，不发送条目。
private struct GeneralModelSection: View {
    @AppStorage(Preferences.Key.generalModelProvider) private var providerName = GeneralModelProvider.anthropic.rawValue

    private let preferences = GeneralModelPreferences()
    private let keyStore = APIKeyStore()

    @State private var savedKey: String?
    @State private var draftKey = ""
    @State private var isEditingKey = false
    @State private var keyError: String?
    @State private var draftModel = ""
    @State private var draftBaseURL = ""
    @State private var models: [String] = []
    @State private var test = TestState.idle

    private var provider: GeneralModelProvider { GeneralModelProvider(rawValue: providerName) ?? .anthropic }

    /// 决策模型已经保存了 OpenAI 的 API Key 时，可以直接用，不用再粘贴一次。填了别的服务地址时用不了。
    private var reusableKey: String? {
        let address = draftBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard provider == .openAI, savedKey == nil,
            address.isEmpty || address == provider.defaultBaseURL.absoluteString
        else { return nil }
        return keyStore.key(for: .openAI)
    }

    var body: some View {
        SettingsSection("General Model") {
            SettingsPicker("Service", icon: "server.rack", selection: providerBinding) {
                ForEach(GeneralModelProvider.allCases, id: \.self) { provider in
                    Text(verbatim: provider.name).tag(provider.rawValue)
                }
            }
            ServerAddressRow(
                draft: $draftBaseURL, prompt: provider.defaultBaseURL.absoluteString, onCommit: commitBaseURL)
            APIKeyRow(
                savedKey: savedKey, draftKey: $draftKey, isEditing: $isEditingKey, error: keyError,
                onSave: { save(draftKey) }, onRemove: removeKey
            ) {
                if let reusableKey {
                    Button("Use the OpenAI Key from the Decision Model") { save(reusableKey) }
                        .buttonStyle(.link)
                }
            }
            ModelRow(
                draft: $draftModel, prompt: provider.defaultModel, models: models, canLoad: savedKey != nil,
                onCommit: commitModel, onLoad: loadModels)
            HStack {
                Spacer()
                TestResultLabel(test: test)
                Button("Test Connection", action: runTest)
                    .disabled(savedKey == nil || test == .running)
            }
        } footer: {
            if provider == .openAI {
                Text("Works with services compatible with OpenAI Chat Completions. Enter their server address.")
            }
            Text(
                "Suggest Categories uses it to propose new categories. Nothing is sent until you start it in Category List and confirm."
            )
        }
        .onAppear(perform: reload)
        .onDisappear {
            commitModel()
            commitBaseURL()
        }
    }

    private func save(_ value: String) {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        do {
            try keyStore.save(key, forGeneralModel: provider)
            savedKey = key
            draftKey = ""
            isEditingKey = false
            keyError = nil
            test = .idle
        } catch {
            keyError = String(localized: "The API key couldn't be saved to the keychain.")
        }
    }

    private func removeKey() {
        try? keyStore.delete(forGeneralModel: provider)
        savedKey = nil
        test = .idle
    }

    private func runTest() {
        commitModel()
        commitBaseURL()
        guard let configuration = preferences.configuration(provider: provider) else {
            test = .needsModel
            return
        }
        test = .running
        Task {
            do {
                test = .succeeded(model: try await GeneralModelClient(configuration: configuration).testConnection())
            } catch let error as ClassificationError {
                test = .failed(error)
            } catch {
                test = .failed(.invalidResponse)
            }
        }
    }

    private func loadModels() {
        commitBaseURL()
        guard let key = savedKey else { return }
        let settings = preferences.settings(for: provider)
        let configuration = GeneralModelConfiguration(
            provider: provider, apiKey: key, model: settings.model,
            baseURL: settings.baseURL.isEmpty ? nil : URL(string: settings.baseURL))
        Task {
            do {
                models = try await GeneralModelClient(configuration: configuration).models()
            } catch let error as ClassificationError {
                test = .failed(error)
            } catch {
                test = .failed(.invalidResponse)
            }
        }
    }

    private var providerBinding: Binding<String> {
        Binding {
            providerName
        } set: { name in
            guard name != providerName else { return }
            // 切换前保存当前草稿，再恢复目标服务自己的模型与地址
            preferences.save(
                .init(
                    model: draftModel.trimmingCharacters(in: .whitespacesAndNewlines),
                    baseURL: draftBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
                for: provider)
            providerName = name
            reload()
        }
    }

    private func commitModel() {
        let value = draftModel.trimmingCharacters(in: .whitespacesAndNewlines)
        var settings = preferences.settings(for: provider)
        guard value != settings.model else { return }
        settings.model = value
        preferences.save(settings, for: provider)
        test = .idle
    }

    private func commitBaseURL() {
        let value = draftBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        var settings = preferences.settings(for: provider)
        guard value != settings.baseURL else { return }
        settings.baseURL = value
        preferences.save(settings, for: provider)
        test = .idle
    }

    private func reload() {
        savedKey = keyStore.key(forGeneralModel: provider)
        let settings = preferences.settings(for: provider)
        draftModel = settings.model
        draftBaseURL = settings.baseURL
        models = []
        isEditingKey = false
        draftKey = ""
        test = .idle
    }
}

extension GeneralModelProvider {
    /// 服务的名称，不翻译。
    var name: String {
        switch self {
        case .anthropic: "Anthropic API"
        case .openAI: "OpenAI API"
        }
    }
}
