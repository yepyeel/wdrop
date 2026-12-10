import AppKit
import Core
import Observation

/// 投放态（PRD-01 §7）：晃动唤出或拖拽进入 Sheet 时的状态，以及按目标和修饰键决定的存储方式（PRD-02 §3、§4）。
@Observable
final class DropModel {
    /// 两个大投放目标（SH-40），以及「钉住到库」下方的集合（SH-44）。
    enum Target: Hashable {
        case shelf, library
        /// 钉住到库，并加入这个集合。
        case collection(ItemCollection.ID)
    }

    /// 正在拖入的内容（SH-47）。
    enum Content: Equatable {
        /// 文件：可以引用、复制或剪切。
        case files(count: Int)
        /// 其他 App 承诺提供的文件（如邮件附件、网页图片）：没有原文件，一律保存副本（SH-42）。
        case promisedFiles(count: Int)
        case image
        case text
    }

    struct Session: Equatable {
        var content: Content
        /// 拖拽开始时的前台 App，即内容的来源（SH-47）。
        var sourceAppName: String?
        /// 鼠标下面的投放目标。
        var target: Target?
        /// 按住的修饰键，只看 ⌥ 和 ⌘（PRD-02 §4）。
        var modifiers: NSEvent.ModifierFlags
    }

    private(set) var session: Session?

    /// 每次进入投放态加 1。`end()` 清空了目标的位置，退场动画没播完就再次拖入时视图会被复用、位置也没变，
    /// 靠它让视图重新报告位置。
    private(set) var generation = 0

    /// 投放目标在 Sheet 中的位置，用来判断鼠标在哪个目标上。
    @ObservationIgnored var targetFrames: [Target: CGRect] = [:]

    var isActive: Bool { session != nil }

    func begin(_ content: Content, sourceAppName: String?) {
        generation &+= 1
        session = Session(content: content, sourceAppName: sourceAppName, target: nil, modifiers: [])
    }

    /// 鼠标移动或修饰键变化时更新。悬停的目标变化时在触控板上给出触觉反馈（SH-40）。
    func update(at location: CGPoint, modifiers: NSEvent.ModifierFlags) {
        guard var session else { return }
        let target = targetFrames.first { $0.value.contains(location) }?.key
        if target != session.target, target != nil {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        session.target = target
        session.modifiers = modifiers.intersection([.option, .command])
        if session != self.session {
            self.session = session
        }
    }

    /// 拖拽离开 Sheet 但投放态保持时调用（D-62）：鼠标下面不再有投放目标。
    func clearTarget() {
        session?.target = nil
    }

    func end() {
        session = nil
        targetFrames = [:]
    }

    // MARK: - 存储方式（PRD-02 §3、§4）

    /// 当前悬停的目标和修饰键对应的存储方式；没有原文件的内容固定为副本（SH-42）。没有悬停在目标上时为 nil。
    var storage: StorageMode? {
        guard let session, let target = session.target else { return nil }
        return Self.storage(for: target, modifiers: session.modifiers, content: session.content)
    }

    /// 修饰键沿用 Finder 的习惯：⌥ 副本、⌘ 剪切、⌥⌘ 引用；不按时用目标的默认方式（暂存 = 引用，库 = 副本）。
    static func storage(for target: Target, modifiers: NSEvent.ModifierFlags, content: Content) -> StorageMode {
        guard case .files = content else { return .copy }
        switch (modifiers.contains(.option), modifiers.contains(.command)) {
        case (true, true): return .reference
        case (true, false): return .copy
        case (false, true): return .moved
        case (false, false): return target == .shelf ? .reference : .copy
        }
    }

    /// D-09：剪切的文件一律放进库，即使投放在「放入暂存」上（SH-43）。
    static func zone(for target: Target, storage: StorageMode) -> Zone {
        storage == .moved || target != .shelf ? .library : .shelf
    }

    /// 剪切悬停在「放入暂存」上：指示条显示「剪切 · 将放入库」，「钉住到库」同时高亮（SH-43）。
    var isRedirectingToLibrary: Bool {
        session?.target == .shelf && storage == .moved
    }

    /// 系统拖拽角标（ST-04）：引用为箭头、副本为加号、剪切无角标，与 Finder 一致。
    var operation: NSDragOperation {
        storage.map(Self.operation(for:)) ?? []
    }

    static func operation(for storage: StorageMode) -> NSDragOperation {
        switch storage {
        case .reference: .link
        case .copy: .copy
        case .moved: .move
        }
    }
}
