import AppKit
import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    /// SH-01：唤出 / 收起 Sheet，默认 ⇧⌘V。开发版默认 ⌃⇧⌘V，测试版默认 ⌃⌥⌘V，和正式版同时运行时不抢快捷键（D-69）。
    #if DEBUG
        static let toggleSheet = Self("toggleSheet", initial: .init(.v, modifiers: [.command, .shift, .control]))
    #elseif BETA
        static let toggleSheet = Self("toggleSheet", initial: .init(.v, modifiers: [.command, .option, .control]))
    #else
        static let toggleSheet = Self("toggleSheet", initial: .init(.v, modifiers: [.command, .shift]))
    #endif
    /// SH-02：直接打开「暂存」「库」标签，默认不设置。
    static let toggleShelf = Self("toggleShelf")
    static let toggleLibrary = Self("toggleLibrary")

    /// 菜单打开时要暂停的全部全局快捷键。
    static let sheetShortcuts: [Self] = [.toggleSheet, .toggleShelf, .toggleLibrary]
}
