import AppKit

/// MW-05、D-104：左上角的 App 主菜单。窗口和编辑命令交给 AppKit 的响应链。
enum MainMenu {
    static func install(for delegate: AppDelegate) {
        let menuBar = NSMenu()
        let windows = windowMenu(for: delegate)
        addSubmenu(applicationMenu(for: delegate), to: menuBar)
        addSubmenu(editMenu(), to: menuBar)
        addSubmenu(windows, to: menuBar)
        NSApp.mainMenu = menuBar
        NSApp.windowsMenu = windows
    }

    private static func applicationMenu(for delegate: AppDelegate) -> NSMenu {
        let menu = NSMenu(title: AppInfo.name)
        menu.addItem(
            withTitle: String(localized: "About \(AppInfo.name)"), action: #selector(AppDelegate.showAbout),
            keyEquivalent: ""
        ).target = delegate
        menu.addItem(.separator())
        menu.addItem(
            withTitle: String(localized: "Settings"), action: #selector(AppDelegate.showSettings),
            keyEquivalent: ","
        ).target = delegate
        menu.addItem(
            withTitle: String(localized: "Check for Updates"), action: #selector(AppDelegate.showUpdate),
            keyEquivalent: ""
        ).target = delegate
        menu.addItem(.separator())

        let services = NSMenu(title: String(localized: "Services"))
        addSubmenu(services, to: menu)
        NSApp.servicesMenu = services
        menu.addItem(.separator())

        menu.addItem(
            withTitle: String(localized: "Hide \(AppInfo.name)"), action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h")
        menu.addItem(
            withTitle: String(localized: "Hide Others"), action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        ).keyEquivalentModifierMask = [.command, .option]
        menu.addItem(
            withTitle: String(localized: "Show All"), action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(
            withTitle: String(localized: "Quit \(AppInfo.name)"), action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q")
        return menu
    }

    private static func editMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Edit"))
        // undo: 和 redo: 是 AppKit 的响应链命令，由当前窗口的 UndoManager 处理。
        menu.addItem(withTitle: String(localized: "Undo"), action: NSSelectorFromString("undo:"), keyEquivalent: "z")
        menu.addItem(withTitle: String(localized: "Redo"), action: NSSelectorFromString("redo:"), keyEquivalent: "z")
            .keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(.separator())
        menu.addItem(withTitle: String(localized: "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        menu.addItem(withTitle: String(localized: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        menu.addItem(withTitle: String(localized: "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        menu.addItem(
            withTitle: String(localized: "Select All"), action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a"
        )
        return menu
    }

    private static func windowMenu(for delegate: AppDelegate) -> NSMenu {
        let menu = NSMenu(title: String(localized: "Window"))
        menu.addItem(
            withTitle: String(localized: "Manager & Settings"), action: #selector(AppDelegate.showManager),
            keyEquivalent: ""
        ).target = delegate
        menu.addItem(
            withTitle: String(localized: "Open Sheet"), action: #selector(AppDelegate.showSheet),
            keyEquivalent: ""
        ).target = delegate
        menu.addItem(.separator())
        menu.addItem(
            withTitle: String(localized: "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m")
        menu.addItem(
            withTitle: String(localized: "Zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        menu.addItem(
            withTitle: String(localized: "Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        menu.addItem(.separator())
        menu.addItem(
            withTitle: String(localized: "Bring All to Front"), action: #selector(NSApplication.arrangeInFront(_:)),
            keyEquivalent: "")
        return menu
    }

    private static func addSubmenu(_ submenu: NSMenu, to menu: NSMenu) {
        let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        menu.addItem(item)
    }
}
