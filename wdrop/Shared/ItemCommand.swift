import Core

/// 对条目的操作（PRD-01 §6、§9），Sheet 的键盘、右键菜单、点击和管理窗口共用，由 `ItemActions` 执行。
/// 粘贴、复制、钉住、删除和恢复可以作用于多选的条目（PRD-01 §6.3），按选择的顺序排列。
enum ItemCommand {
    /// ↩ / ⇧↩：粘贴到前台 App（CB-21、CB-22）。多选时见 CB-25。只用于 Sheet。
    case paste([Item], plainText: Bool)
    /// ⌘C：复制到系统剪贴板，不粘贴。
    case copy([Item])
    /// ⌘P：钉住到库（CB-33）。
    case pin([Item])
    /// ⌘⌫：删除；库中的条目进入「最近删除」（CB-34、ST-23）。
    case delete([Item])
    /// 从「最近删除」恢复（MW-02）。
    case restore([Item])
    /// ⌘O：用默认 App 打开链接或文件。
    case open(Item)
    /// ⌘R：在 Finder 中显示文件（ST-34）。
    case revealInFinder(Item)
    /// 空格：快速查看（PRD-01 §6.1）。只用于 Sheet。
    case quickLook(Item)
    /// 存储方式 ▸（PRD-02 §8）：引用转为副本。
    case convertToCopy(Item)
    /// 存储方式 ▸：引用剪切进库（PRD-02 §9）。
    case moveIntoLibrary(Item)
    /// 存储方式 ▸：剪切的文件放回原处。
    case putBack(Item)
    /// 存储方式 ▸：导出到用户选择的文件夹。
    case export(Item)
    /// 存储方式 ▸：引用丢失后重新定位。
    case relocate(Item)
    /// 分类 ▸（JV-20）：手动设置分类，nil 表示没有分类。之后不会被自动结果覆盖。管理窗口中可以批量修改（MW-01）。
    case setCategory([Item], String?)
    /// JV-21：手动分类需先确认，重新请求服务。
    case recategorize([Item])
    /// 文本变换 ▸（CB-26）：变换条目的文字后粘贴，不改动原条目。只用于 Sheet。
    case transformText(Item, TextTransform)
    /// 标记或取消敏感内容（CB-15、D-36）。
    case setSensitive(Item, Bool)
    /// 加入集合 ▸（ST-24）：还不在库中的条目先钉住到库。
    case addToCollection([Item], ItemCollection)
    /// 加入集合 ▸ → 新建集合：输入名称，新建后加入。
    case addToNewCollection([Item])
    /// 从当前的集合中移出，条目留在库中。
    case removeFromCollection([Item], ItemCollection)
    /// 重命名（ST-25）：只改 wdrop 中的显示名，导出时使用新名称。
    case rename(Item)
    /// ⌘E：修改内容和名称（ST-26）；内容不能修改的条目改为重命名（ST-25）。
    case edit(Item)
    /// 新建文本（ST-27）：写一段文字放进库，传入集合时同时加入它。
    case newText(ItemCollection?)
    /// 新建空集合（ST-24）。
    case newCollection
    /// 修改集合的名称和颜色（ST-24、D-87）。
    case editCollection(ItemCollection)
    /// 删除集合，先确认（ST-24）。
    case deleteCollection(ItemCollection)
    /// 复制路径（ST-35）：只用于引用的文件，库中的路径不交给其他 App（D-11、D-42）。
    case copyPath([Item])
}
