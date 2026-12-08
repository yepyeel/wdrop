import Core
import SwiftUI

/// 加入集合 ▸（ST-24、PRD-01 §6.2），Sheet 和管理窗口的右键菜单共用。还不在库中的条目先钉住到库；
/// 正在看某个集合时，还可以从中移出。
struct CollectionMenu: View {
    let items: [Item]
    let collections: [ItemCollection]
    /// 正在看的集合，不在「加入集合 ▸」中列出。
    var current: ItemCollection?
    let perform: (ItemCommand) -> Void

    var body: some View {
        Menu("Add to Collection") {
            CollectionMenuItems(items: items, collections: collections, current: current, perform: perform)
        }
        if let current {
            Button("Remove from “\(current.name)”") { perform(.removeFromCollection(items, current)) }
        }
    }
}

/// 「加入集合 ▸」中的菜单项：各个集合，以及「新建集合」。管理窗口的工具栏按钮也用它。
struct CollectionMenuItems: View {
    let items: [Item]
    let collections: [ItemCollection]
    var current: ItemCollection?
    let perform: (ItemCommand) -> Void

    var body: some View {
        let others = collections.filter { $0.id != current?.id }
        ForEach(others) { collection in
            Button {
                perform(.addToCollection(items, collection))
            } label: {
                Label {
                    Text(verbatim: collection.name)
                } icon: {
                    Image(nsImage: collection.color.menuImage)
                }
                .labelStyle(.titleAndIcon)
            }
        }
        if !others.isEmpty {
            Divider()
        }
        Button("New Collection") { perform(.addToNewCollection(items)) }
    }
}
