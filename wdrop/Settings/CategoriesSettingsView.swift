import Capture
import Classification
import Core
import SwiftUI

/// 设置 → 类目列表（PRD-03 §6、JV-13、D-84）：启用、停用、改名和添加类目，以及 AI 整理类目。
/// 类目变化后分类队列按新的选项重新开始；已有条目的分类不变，要在智能分类页重新分类（JV-22）。
struct CategoriesSettingsView: View {
    let controller: ClassificationController
    let database: AppDatabase
    let onOpen: (SettingsPage, LocalizedStringResource) -> Void

    @AppStorage(Preferences.Key.classificationEnabled) private var isClassificationEnabled = false

    @State private var catalog = CategoryCatalog.stored()
    @State private var editing: EditTarget?
    @State private var deleting: CategoryCatalog.Custom?
    @State private var deletingItemCount = 0
    @State private var isConfirmingSuggestion = false
    @State private var suggestion = SuggestionState.idle
    @State private var selected: Set<String> = []
    @State private var suggestionTask: Task<Void, Never>?
    @State private var addedSummary: AddedSummary?

    private enum SuggestionState: Equatable {
        case idle
        case running(CategorySuggester.Phase)
        case finished(CategorySuggestion)
        case failed(ClassificationError)
    }

    private struct AddedSummary: Equatable {
        let categories: Int
        let items: Int
    }

    private var generalModelConfiguration: GeneralModelConfiguration? { GeneralModelPreferences().configuration() }
    private var decisionConfiguration: ClassifierConfiguration? { controller.configuration() }

    /// D-86、U-08：整理类目还缺的配置在哪一页，以及跳转后的顶部引导说明。
    private var missingRequirement: (page: SettingsPage, message: LocalizedStringResource)? {
        if generalModelConfiguration == nil {
            return (.models, "Configure a general model before using Suggest Categories.")
        }
        if decisionConfiguration == nil {
            return (.models, "Configure a decision model before using Suggest Categories.")
        }
        if !isClassificationEnabled {
            return (.classification, "Turn on Smart Categories before using Suggest Categories.")
        }
        return nil
    }

    var body: some View {
        SettingsForm(.categories) {
            suggestionSection

            SettingsSection("Your Categories") {
                if catalog.custom.isEmpty {
                    SettingsEmptyRow("No custom categories yet")
                } else {
                    ForEach(catalog.custom) { category in
                        row(key: category.key, title: Text(verbatim: category.name), detail: category.description) {
                            editing = .custom(category)
                        }
                    }
                }
            } accessory: {
                Button("Add Category") { editing = .new }
                    .disabled(!catalog.canAdd)
            } footer: {
                Text("After changing the list, use Recategorize in Smart Categories to update existing items.")
            }

            SettingsSection("Built-In Categories") {
                ForEach(Categories.defaults.filter { $0.key != Categories.other }, id: \.key) { category in
                    row(
                        key: category.key, title: Text(CategoryName.title(for: category.key)),
                        note: Categories.imageOnly.contains(category.key) ? Text("Manual only") : nil
                    ) {
                        editing = .builtIn(category.key)
                    }
                }
                SettingsRow(title: Text(CategoryName.title(for: Categories.other))) {
                    Text("Always on").foregroundStyle(.secondary)
                }
            }
        }
        .sheet(item: $editing) { target in
            CategoryEditor(
                target: target, catalog: catalog,
                onSave: { update in
                    apply(update)
                    editing = nil
                },
                onDelete: { category in
                    editing = nil
                    deletingItemCount = (try? database.itemCount(inCategory: category.key)) ?? 0
                    deleting = category
                },
                onCancel: { editing = nil })
        }
        .confirmationDialog(
            "Delete This Category?", isPresented: isDeleting, titleVisibility: .visible, presenting: deleting
        ) { category in
            Button("Delete", role: .destructive) { delete(category) }
        } message: { _ in
            Text("\(deletingItemCount) items lose this category. The items themselves aren't deleted.")
        }
        .confirmationDialog(
            "Suggest Categories?", isPresented: $isConfirmingSuggestion, titleVisibility: .visible
        ) {
            Button("Suggest Categories", action: suggest)
        } message: {
            if let generalModelConfiguration, let decisionConfiguration {
                Text(
                    "wdrop will send the name, type, source app and up to \(CategorySuggester.excerptLength) characters of text of up to \(CategorySuggester.sampleLimit) items in Other or Uncategorized to \(generalModelConfiguration.provider.name), then try the suggestions with \(decisionConfiguration.provider.name). Images, original files, sensitive content and items from ignored apps aren't sent."
                )
            }
        }
        .onAppear { catalog = CategoryCatalog.stored() }
        .onDisappear { suggestionTask?.cancel() }
    }

    private var isDeleting: Binding<Bool> {
        Binding {
            deleting != nil
        } set: {
            if !$0 { deleting = nil }
        }
    }

    private func row(
        key: String, title: Text, detail: String? = nil, note: Text? = nil, onEdit: @escaping () -> Void
    ) -> some View {
        SettingsRow {
            HStack(spacing: 6) {
                title
                if let note { note.font(.system(size: 11)).foregroundStyle(.secondary) }
            }
            if let detail {
                Text(verbatim: detail).settingsDescription().lineLimit(2)
            }
        } control: {
            // 每行都有，用图标代替文字链接，列表不显得拥挤
            Button(action: onEdit) {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .help(Text("Edit"))
            .accessibilityLabel(Text("Edit"))
            Toggle("Enabled", isOn: enabledBinding(key)).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }

    private func enabledBinding(_ key: String) -> Binding<Bool> {
        Binding {
            catalog.isEnabled(key)
        } set: { isOn in
            catalog.setEnabled(isOn, for: key)
            commit()
        }
    }

    private func commit() {
        catalog.save()
        controller.apply()
    }

    private func apply(_ update: CategoryEditor.Update) {
        switch update {
        case .add(let name, let description): catalog.add(name: name, description: description)
        case .edit(let key, let name, let description): catalog.update(key, name: name, description: description)
        case .rename(let key, let name): catalog.rename(key, to: name)
        }
        commit()
    }

    private func delete(_ category: CategoryCatalog.Custom) {
        catalog.remove(category.key)
        commit()
        _ = try? database.removeCategory(category.key)
    }

    // MARK: - AI 整理类目（JV-13）

    @ViewBuilder private var suggestionSection: some View {
        SettingsSection("AI Suggestions") {
            SettingsRow("Find New Categories", icon: "wand.and.stars") {
                if case .running = suggestion {
                    ProgressView().controlSize(.small)
                    Button("Cancel") {
                        suggestionTask?.cancel()
                        suggestion = .idle
                    }
                } else {
                    Button("Suggest Categories") {
                        addedSummary = nil
                        if let missingRequirement {
                            onOpen(missingRequirement.page, missingRequirement.message)
                        } else {
                            isConfirmingSuggestion = true
                        }
                    }
                }
            }
            if case .finished(.suggested(let candidates, _)) = suggestion, !candidates.isEmpty {
                ForEach(candidates) { candidate in
                    Toggle(isOn: selectionBinding(candidate.id)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: candidate.name)
                            Text(verbatim: candidate.definition.description)
                                .settingsDescription()
                            Text("Would hold \(candidate.matchedItems.count) items")
                                .settingsDescription()
                            Text(verbatim: candidate.exampleTitles.joined(separator: " · "))
                                .font(.system(size: 12)).foregroundStyle(.tertiary).lineLimit(1)
                        }
                    }
                    .toggleStyle(.checkbox)
                }
                HStack {
                    Spacer()
                    Button("Add Selected") { add(candidates) }
                        .disabled(selected.isEmpty)
                }
            }
        } footer: {
            suggestionFooter
        }
    }

    @ViewBuilder private var suggestionFooter: some View {
        if let addedSummary {
            Text("Added \(addedSummary.categories) categories. Queued \(addedSummary.items) items.")
        } else {
            switch suggestion {
            case .running(.generating): Text("Asking the general model")
            case .running(.testing): Text("Trying the suggestions on your items")
            case .finished(.notEnoughItems(let found, let needed)):
                Text("Only \(found) items are in Other or Uncategorized. At least \(needed) are needed.")
            case .finished(.catalogFull):
                Text("You have \(CategoryCatalog.suggestionLimit) categories on. Turn some off first.")
            case .finished(.suggested(let candidates, let rejected)) where candidates.isEmpty:
                if rejected > 0 {
                    Text("\(rejected) suggestions didn't fit your items well enough, so none are shown.")
                } else {
                    Text("Your items don't have much in common yet. No new categories are needed.")
                }
            case .finished: Text("Each suggestion was tried on your items. Nothing changes until you add it.")
            case .failed(let error): Text(error.message).foregroundStyle(.red)
            case .idle:
                if generalModelConfiguration == nil {
                    Text("Suggesting categories needs a general model. Click the button to set it up.")
                } else if decisionConfiguration == nil {
                    Text("Suggesting categories needs a decision model. Click the button to set it up.")
                } else if !isClassificationEnabled {
                    Text("Suggesting categories needs Smart Categories turned on. Click the button to turn it on.")
                } else {
                    Text("Looks through items in Other or Uncategorized. Nothing changes until you add a suggestion.")
                }
            }
        }
    }

    private func selectionBinding(_ id: String) -> Binding<Bool> {
        Binding {
            selected.contains(id)
        } set: { isOn in
            if isOn { selected.insert(id) } else { selected.remove(id) }
        }
    }

    private func suggest() {
        guard let generalModelConfiguration, let decisionConfiguration else { return }
        let suggester = CategorySuggester(
            database: database, generalModel: GeneralModelClient(configuration: generalModelConfiguration),
            decisions: DecisionClient(configuration: decisionConfiguration), catalog: catalog,
            zones: ClassificationPreferences().zones,
            ignoredApps: ClipboardPolicy(userDefaults: .standard).ignoredApps,
            language: Bundle.main.preferredLocalizations.first ?? "en")
        selected = []
        suggestion = .running(.generating)
        suggestionTask = Task {
            do {
                let result = try await Self.run(suggester) { phase in
                    Task { @MainActor in
                        if case .running = suggestion { suggestion = .running(phase) }
                    }
                }
                guard !Task.isCancelled else { return }
                if case .suggested(let candidates, _) = result { selected = Set(candidates.map(\.id)) }
                suggestion = .finished(result)
            } catch let error as ClassificationError {
                if !Task.isCancelled { suggestion = .failed(error) }
            } catch {
                if !Task.isCancelled, !(error is CancellationError) { suggestion = .failed(.invalidResponse) }
            }
        }
    }

    @concurrent private static func run(
        _ suggester: CategorySuggester, onPhase: @escaping @Sendable (CategorySuggester.Phase) -> Void
    ) async throws -> CategorySuggestion {
        try await suggester.run(onPhase: onPhase)
    }

    /// 添加用户选中的候选，再把试算中归进它们的条目重新分类。手动设置过分类的条目不动（JV-20）。
    private func add(_ candidates: [CategoryCandidate]) {
        var added = 0
        var ids: [Item.ID] = []
        for candidate in candidates where selected.contains(candidate.id) {
            let key = catalog.add(
                name: candidate.name, description: candidate.definition.description, keySource: candidate.englishName)
            guard key != nil else { continue }
            added += 1
            ids += candidate.matchedItems
        }
        commit()
        let queued =
            (try? database.enqueueClassification(
                zones: ClassificationPreferences().zones,
                ignoredApps: ClipboardPolicy(userDefaults: .standard).ignoredApps, reclassify: true, ids: ids)) ?? 0
        controller.apply()
        addedSummary = AddedSummary(categories: added, items: queued)
        suggestion = .idle
        selected = []
    }
}

/// 要编辑的类目。
enum EditTarget: Identifiable {
    case new
    case custom(CategoryCatalog.Custom)
    case builtIn(String)

    var id: String {
        switch self {
        case .new: "new"
        case .custom(let category): category.key
        case .builtIn(let key): key
        }
    }
}

/// 添加或修改一个类目。描述要写英文：分类服务对英文的准确率最高（PRD-03 §5.3）。
private struct CategoryEditor: View {
    enum Update {
        case add(name: String, description: String)
        case edit(key: String, name: String, description: String)
        case rename(key: String, name: String)
    }

    let target: EditTarget
    let catalog: CategoryCatalog
    let onSave: (Update) -> Void
    let onDelete: (CategoryCatalog.Custom) -> Void
    let onCancel: () -> Void

    @State private var name = ""
    @State private var description = ""

    private var isBuiltIn: Bool {
        if case .builtIn = target { true } else { false }
    }

    private var canSave: Bool {
        isBuiltIn
            || (!name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                if case .builtIn(let key) = target {
                    TextField(
                        "Name", text: $name, prompt: Text(CategoryName.title(for: key)))
                    Text("Leave empty to use the default name.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    TextField("Name", text: $name)
                    TextField("Description", text: $description, axis: .vertical)
                        .lineLimit(2...4)
                    Text("Describe what belongs here in English. The service uses this to decide.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            HStack {
                if case .custom(let category) = target {
                    Button("Delete", role: .destructive) { onDelete(category) }
                }
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
            .padding()
        }
        .frame(width: 420)
        .onAppear(perform: load)
    }

    private func load() {
        switch target {
        case .new: break
        case .custom(let category):
            name = category.name
            description = category.description
        case .builtIn(let key): name = catalog.renamed[key] ?? ""
        }
    }

    private func save() {
        switch target {
        case .new: onSave(.add(name: name, description: description))
        case .custom(let category): onSave(.edit(key: category.key, name: name, description: description))
        case .builtIn(let key): onSave(.rename(key: key, name: name))
        }
    }
}
