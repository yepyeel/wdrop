import AppKit
import Capture
import Core
import OSLog
import Storage
import SwiftUI

/// 对卡片的操作（PRD-01 §6，PRD-04 §5）。粘贴、快速查看和文本变换只在 Sheet 中使用，在这里处理；
/// 其他操作和管理窗口共用，见 `ItemActions`。
extension SheetController: ItemActions.Host {
    func perform(_ command: ItemCommand) {
        do {
            switch command {
            case .paste(let items, let plainText): try paste(items, plainText: plainText)
            case .quickLook(let item):
                // 预览当前的卡片时保留多选
                if cards.selection != item.id {
                    cards.select(item.id)
                }
                quickLook.show(item, on: panel.screen, aboveSheetHeight: height)
            case .transformText(let item, let transform): try paste(item, transformedBy: transform)
            case .newCollection:
                // ST-24：新建后显示这个集合，和投放到集合时一样（SH-44）
                Task {
                    if let collection = await actions.createCollection(), isShown {
                        model.showLibrary(.collection(collection.id))
                    }
                }
            case .newText(let collection):
                // SH-46：回到库中并定位到新条目
                Task {
                    guard let item = await actions.newText(in: collection), isShown else { return }
                    model.showLibrary(collection.map { .collection($0.id) } ?? .all)
                    cards.select(item.id)
                }
            default: actions.perform(command)
            }
        } catch StorageError.notFound {
            showToast("The original file can't be found.", systemImage: "exclamationmark.triangle")
        } catch {
            report(error)
        }
    }

    func report(_ error: any Error) {
        actions.report(error)
    }

    func withProgress<T: Sendable>(
        _ title: LocalizedStringKey, systemImage: String, _ work: @escaping @Sendable (Progress) throws -> T
    ) async throws -> T {
        try await actions.withProgress(title, systemImage: systemImage, work)
    }

    func inBackground<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await actions.inBackground(work)
    }

    func offerUndo(_ message: LocalizedStringKey, systemImage: String, undo: @escaping () throws -> Void) {
        actions.offerUndo(message, systemImage: systemImage, undo: undo)
    }

    // MARK: - ItemActions.Host

    var screen: NSScreen? { panel.screen }

    /// 在 Sheet 上弹出确认卡片：期间 Sheet 不因失去 key 状态而收起，结束后重新接收键盘输入。
    func withConfirmation<T>(_ body: () async -> T) async -> T {
        isAskingConfirmation = true
        let result = await body()
        isAskingConfirmation = false
        if isShown {
            panel.makeKeyAndOrderFront(nil)
        }
        return result
    }

    /// ST-26、ST-27、D-89：编辑卡片可以一直开着，期间 Sheet 照常按 SH-06 收起，只是焦点在 Sheet 和卡片之间切换时不收起
    /// （见 `windowDidResignKey`）。卡片关闭时 Sheet 还开着，就重新接收键盘输入。
    func withTextEntry<T>(_ body: () async -> T) async -> T {
        let result = await body()
        if isShown {
            panel.makeKeyAndOrderFront(nil)
        }
        return result
    }

    /// 文件选择面板等会激活 wdrop，Sheet 失去 key 状态；期间不收起。
    /// SH-08：关闭后把原来的前台 App 切回前台，之后粘贴才能落到它上面（CB-21）；它回到前台后 Sheet 再接收键盘输入。
    func runModal<T>(_ body: () -> T) -> T {
        let previous = NSWorkspace.shared.frontmostApplication.flatMap {
            $0.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : $0
        }
        isAskingConfirmation = true
        NSApp.activate()
        let result = body()
        guard let previous else {
            finishModal()
            return result
        }
        NSApp.yieldActivation(to: previous)
        previous.activate(from: .current, options: [])
        Task {
            // 切换是异步的：等原来的 App 回到前台，期间 Sheet 失去 key 状态也不收起；最多等 1 秒
            var attempts = 0
            while NSWorkspace.shared.frontmostApplication?.processIdentifier != previous.processIdentifier,
                attempts < 50
            {
                attempts += 1
                try? await Task.sleep(for: .milliseconds(20))
            }
            finishModal()
        }
        return result
    }

    private func finishModal() {
        isAskingConfirmation = false
        if isShown {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    /// 打开文件或在 Finder 中显示之后收起 Sheet。
    func didHandOff() {
        hide()
    }

    // MARK: - 粘贴

    private func paste(_ items: [Item], plainText: Bool) throws {
        guard !items.isEmpty else { return }
        let (content, pasted) = try actions.content(of: items, plainText: plainText)
        let now = Date.now
        paste(writing: content.write(to:)) { try self.recordUse(of: pasted, at: now) }
        if pasted.count < items.count {
            showToast(
                "Pasted text only · skipped ^[\(items.count - pasted.count) item](inflect: true)",
                systemImage: "text.alignleft")
        }
    }

    /// CB-26：变换条目的全部文字后作为纯文本粘贴；文字不符合要求时提示原因，什么都不写。
    private func paste(_ item: Item, transformedBy transform: TextTransform) throws {
        let text = try actions.plainText(of: item, in: database.representations(of: item))
        guard let result = transform.apply(to: text) else {
            showToast(transform.failureMessage, systemImage: "exclamationmark.triangle")
            return
        }
        let now = Date.now
        paste(writing: ItemActions.Content.text(result).write(to:)) { try self.recordUse(of: [item], at: now) }
    }

    /// CB-24：粘贴后把剪贴板中的条目移到最前（设置项，默认开）；多选时按选择的顺序从左往右排，跳过的不动。
    /// `date` 是按下回车的时刻：写入时已经过了收起动画的时间，这期间复制的新内容仍然要排在前面。
    private func recordUse(of items: [Item], at date: Date) throws {
        let movesToFront = UserDefaults.standard.bool(forKey: Preferences.Key.clipboardMovesPastedToFront)
        var moveEntries: [(id: Item.ID, date: Date)] = []
        var touchEntries: [(id: Item.ID, date: Date)] = []
        for (offset, item) in items.enumerated() {
            let entry = (id: item.id, date: date.addingTimeInterval(-Double(offset) / 1_000))
            if movesToFront && item.zone == .clipboard && item.deletedAt == nil {
                moveEntries.append(entry)
            } else {
                touchEntries.append(entry)
            }
        }
        if !moveEntries.isEmpty {
            try database.markUsed(moveEntries, movesToFront: true)
        }
        if !touchEntries.isEmpty {
            try database.markUsed(touchEntries, movesToFront: false)
        }
    }
}
