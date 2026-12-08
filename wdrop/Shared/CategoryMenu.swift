import Classification
import Core
import SwiftUI

/// 分类 ▸（JV-20、PRD-01 §6.2）：手动选择分类，所有条目都是这个分类时打勾。手动设置的分类不会被自动结果覆盖。
/// 管理窗口中可以一起修改多个条目的分类（MW-01）。
struct CategoryMenu: View {
    @AppStorage(Preferences.Key.classificationEnabled) private var classificationEnabled = false
    @AppStorage(Preferences.Key.classificationClipboard) private var includesClipboard = false
    @AppStorage(Preferences.Key.classificationShelf) private var includesShelf = true
    @AppStorage(Preferences.Key.classificationLibrary) private var includesLibrary = true
    let items: [Item]
    let perform: (ItemCommand) -> Void

    var body: some View {
        Menu("Category") {
            Toggle("None", isOn: choosing(nil))
            Divider()
            ForEach(CategoryCatalog.stored().selectableKeys, id: \.self) { key in
                Toggle(isOn: choosing(key)) { Text(CategoryName.title(for: key)) }
            }
        }
        Button("Recategorize") { perform(.recategorize(items)) }
            .disabled(
                !classificationEnabled
                    || !items.contains { item in
                        let included =
                            switch item.zone {
                            case .clipboard: includesClipboard
                            case .shelf: includesShelf
                            case .library: includesLibrary
                            }
                        return included && !item.isSensitive && item.kind != .image && item.deletedAt == nil
                    })
    }

    private func choosing(_ category: String?) -> Binding<Bool> {
        Binding {
            items.allSatisfy { $0.category == category }
        } set: { _ in
            perform(.setCategory(items, category))
        }
    }
}
