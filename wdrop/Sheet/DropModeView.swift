import AppKit
import Core
import SwiftUI

/// 投放态（PRD-01 §7，设计稿「交互原型 · 晃动投放」）：顶部是正在拖入的内容，中间是两个大投放目标，
/// 底部是存储方式指示条。拖拽本身由 `SheetContainerView` 接收，投放目标在窗口中的位置记在 `DropModel` 中。
struct DropModeView: View {
    /// SH-44：「钉住到库」下方最多列出几个集合，最近用过的在前。
    private static let collectionLimit = 6

    let drop: DropModel
    let session: DropModel.Session
    /// SH-44：库中的集合，最近用过的在前。
    let collections: [ItemCollection]

    var body: some View {
        VStack(spacing: 12) {
            header
                .frame(height: 30)
            HStack(spacing: 14) {
                let isFileDrop: Bool = if case .files = session.content { true } else { false }
                let shelfHot = session.target == .shelf && !drop.isRedirectingToLibrary
                let libraryHot = session.target == .library
                DropTargetView(
                    target: .shelf, title: "Add to Shelf", subtitle: "Temporary, gone when you're done",
                    systemImage: "tray.and.arrow.down", isHot: shelfHot,
                    activeStorage: isFileDrop && shelfHot ? drop.storage : nil, drop: drop)
                VStack(spacing: 8) {
                    DropTargetView(
                        target: .library, title: "Pin to Library", subtitle: "Kept until you delete it",
                        systemImage: "archivebox", isHot: libraryHot,
                        isRedirected: drop.isRedirectingToLibrary,
                        activeStorage: isFileDrop && libraryHot && !drop.isRedirectingToLibrary ? drop.storage : nil,
                        drop: drop)
                    if !collections.isEmpty {
                        CollectionTargets(
                            collections: Array(collections.prefix(Self.collectionLimit)), hot: session.target,
                            drop: drop)
                    }
                }
            }
            indicator
                .frame(height: 34)
        }
        .padding(.bottom, 16)
    }

    // MARK: - 顶部（SH-47）

    private var header: some View {
        HStack {
            Group {
                switch session.content {
                case .files(let count), .promisedFiles(let count):
                    Text("Dragging ^[\(count) file](inflect: true)").bold()
                case .image: Text("Dragging an image").bold()
                case .text: Text("Dragging text").bold()
                }
            }
            if let source = session.sourceAppName {
                Text("(from \(source))")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text("Press Esc before releasing to cancel")
                .foregroundStyle(.secondary)
        }
        .font(.system(size: 13))
        .padding(.horizontal, 4)
    }

    // MARK: - 存储方式指示条（SH-41、SH-42、SH-43、U-04）

    @ViewBuilder private var indicator: some View {
        if case .files = session.content {
            // U-04：采用弹性三段布局替代固定宽 + overlay，杜绝窄屏下说明与修饰键提示重叠。
            HStack(spacing: 14) {
                StorageModes(current: drop.storage)
                    .fixedSize()
                caption
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .minimumScaleFactor(0.88)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ModifierHints(modifiers: session.modifiers)
                    .fixedSize()
            }
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity)
        } else {
            // SH-42：没有原文件的内容一律保存一份副本
            Group {
                if case .promisedFiles = session.content {
                    Text("These files come from another app, so wdrop saves a copy.")
                } else {
                    Text("Text and web images have no original file, so wdrop always saves a copy.")
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        }
    }

    private var caption: Text {
        if drop.isRedirectingToLibrary {
            return Text(
                """
                \(Text("Cut · goes to the library").bold())\
                \(Text(" · Cut files aren't cleaned up with the shelf").foregroundStyle(.secondary))
                """)
        }
        switch drop.storage {
        case .reference:
            return Text(
                """
                \(StorageBadge.title(for: .reference).bold())\
                \(Text(" · The original stays put; wdrop remembers where it is").foregroundStyle(.secondary))
                """)
        case .copy:
            return Text(
                """
                \(StorageBadge.title(for: .copy).bold())\
                \(Text(" · A separate copy; the original isn't touched").foregroundStyle(.secondary))
                """)
        case .moved:
            return Text(
                """
                \(StorageBadge.title(for: .moved).bold())\
                \(Text(" · The file moves into the library; you can put it back").foregroundStyle(.secondary))
                """)
        case nil:
            return Text("Drop on a target above. The shelf keeps a reference; the library keeps a copy.")
                .foregroundStyle(.secondary)
        }
    }
}

/// 一个大投放目标（SH-40）：悬停时放大到 1.03 倍并高亮（PRD-01 §8）。
private struct DropTargetView: View {
    private static let fill = Color(light: NSColor(white: 1, alpha: 0.42), dark: NSColor(white: 1, alpha: 0.05))
    private static let edge = Color(
        light: NSColor(srgbRed: 60 / 255, green: 60 / 255, blue: 67 / 255, alpha: 0.3),
        dark: NSColor(srgbRed: 235 / 255, green: 235 / 255, blue: 245 / 255, alpha: 0.3))

    let target: DropModel.Target
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    let systemImage: String
    let isHot: Bool
    /// SH-43：剪切悬停在「放入暂存」上时，标出「剪切的文件会放到这里」。
    var isRedirected = false
    /// U-04：悬停目标时在右上角实时显示当前生效的存储方式徽章。
    var activeStorage: StorageMode? = nil
    let drop: DropModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let shape = RoundedRectangle(cornerRadius: 18)

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(isHot || isRedirected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .padding(.bottom, 4)
            Text(title)
                .font(.system(size: 17, weight: .semibold))
            Text(subtitle)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(isHot ? AnyShapeStyle(Color.accentColor.opacity(0.12)) : AnyShapeStyle(Self.fill), in: shape)
        .overlay {
            if isHot || isRedirected {
                shape.strokeBorder(Color.accentColor, lineWidth: 1.5)
            } else {
                shape.strokeBorder(Self.edge, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
            }
        }
        .overlay(alignment: .top) {
            if isRedirected {
                Label("Cut files go here", systemImage: "scissors")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 22)
                    .background(Color.accentColor, in: Capsule())
                    .padding(.top, 10)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .overlay(alignment: .topTrailing) {
            if let activeStorage {
                Label {
                    StorageBadge.title(for: activeStorage)
                } icon: {
                    Image(systemName: StorageBadge.systemImage(for: activeStorage))
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .frame(height: 22)
                .background(activeStorage == .moved ? Color.orange : Color.accentColor, in: Capsule())
                .padding(.top, 10)
                .padding(.trailing, 10)
                .transition(reduceMotion ? .opacity : .scale(scale: 0.85).combined(with: .opacity))
            }
        }
        .shadow(color: .accentColor.opacity(isHot ? 0.15 : 0), radius: 4)
        .scaleEffect(isHot && !reduceMotion ? 1.03 : 1)
        .animation(.spring(duration: 0.2, bounce: 0.4), value: isHot)
        .animation(.spring(duration: 0.28, bounce: 0.4), value: isRedirected)
        .animation(.spring(duration: 0.22, bounce: 0.35), value: activeStorage)
        // 窗口坐标（左上角为原点），和 SheetContainerView 中拖拽的位置一致
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            drop.targetFrames[target] = frame
        }
    }
}

/// SH-44：「钉住到库」下方的集合，投放到某个集合时钉住到库并加入它。悬停的集合高亮。
private struct CollectionTargets: View {
    let collections: [ItemCollection]
    let hot: DropModel.Target?
    let drop: DropModel

    var body: some View {
        HStack(spacing: 8) {
            ForEach(collections) { collection in
                let isHot = hot == .collection(collection.id)
                Label {
                    Text(verbatim: collection.name)
                        .lineLimit(1)
                } icon: {
                    Image(systemName: isHot ? "folder.fill" : "folder")
                        // D-87：和库中卡片的色块对应
                        .foregroundStyle(isHot ? AnyShapeStyle(.white) : AnyShapeStyle(collection.color.color))
                }
                .font(.system(size: 12.5, weight: isHot ? .semibold : .medium))
                .foregroundStyle(isHot ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                .padding(.horizontal, 12)
                .frame(maxWidth: 180)
                .frame(height: 30)
                .background(
                    // U-04、D-87：悬停集合时使用集合自身颜色高亮，与侧边栏和库卡片色彩一致。
                    isHot ? AnyShapeStyle(collection.color.color) : AnyShapeStyle(Color.primary.opacity(0.06)),
                    in: Capsule()
                )
                .scaleEffect(isHot ? 1.04 : 1)
                .animation(.spring(duration: 0.2, bounce: 0.4), value: isHot)
                // 窗口坐标（左上角为原点），和 SheetContainerView 中拖拽的位置一致
                .onGeometryChange(for: CGRect.self) { proxy in
                    proxy.frame(in: .global)
                } action: { frame in
                    drop.targetFrames[.collection(collection.id)] = frame
                }
                .accessibilityLabel(Text("Pin to “\(collection.name)”"))
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// 引用 · 副本 · 剪切，当前的方式高亮，变化时轻微弹出（PRD-01 §8）。
private struct StorageModes: View {
    let current: StorageMode?
    private static let trackFill = Color(
        light: NSColor(srgbRed: 118 / 255, green: 118 / 255, blue: 128 / 255, alpha: 0.14),
        dark: NSColor(srgbRed: 118 / 255, green: 118 / 255, blue: 128 / 255, alpha: 0.3))
    private static let selectedFill = Color(light: .white, dark: NSColor(white: 1, alpha: 0.22))

    var body: some View {
        HStack(spacing: 2) {
            ForEach([StorageMode.reference, .copy, .moved], id: \.self) { mode in
                let isOn = mode == current
                HStack(spacing: 6) {
                    Image(systemName: StorageBadge.systemImage(for: mode))
                    StorageBadge.title(for: mode)
                }
                .font(.system(size: 13, weight: isOn ? .semibold : .medium))
                .foregroundStyle(isOn ? .primary : .secondary)
                .padding(.horizontal, 14)
                .frame(height: 28)
                .background {
                    if isOn {
                        Capsule().fill(Self.selectedFill).shadow(color: .black.opacity(0.12), radius: 1.5, y: 1)
                    }
                }
                .scaleEffect(isOn ? 1 : 0.98)
            }
        }
        .padding(3)
        .background(Self.trackFill, in: Capsule())
        .animation(.spring(duration: 0.3, bounce: 0.5), value: current)
    }
}

/// U-04、ST-03：⌥ 副本 · ⌘ 剪切 · ⌥⌘ 引用，实体键帽样式，按住时高亮。
private struct ModifierHints: View {
    let modifiers: NSEvent.ModifierFlags

    var body: some View {
        HStack(spacing: 10) {
            hint("⌥", .copy, isOn: modifiers == .option)
            hint("⌘", .moved, isOn: modifiers == .command)
            hint("⌥⌘", .reference, isOn: modifiers == [.option, .command])
        }
        .font(.system(size: 11.5))
    }

    private func hint(_ keys: String, _ storage: StorageMode, isOn: Bool) -> some View {
        HStack(spacing: 4) {
            Text(verbatim: keys)
                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                .foregroundStyle(isOn ? Color.white : .primary)
                .padding(.horizontal, 6)
                .frame(height: 20)
                .background(
                    isOn ? (storage == .moved ? Color.orange : Color.accentColor) : Color.primary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
                .overlay {
                    if !isOn {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
                    }
                }
            StorageBadge.title(for: storage)
                .fontWeight(isOn ? .semibold : .regular)
                .foregroundStyle(isOn ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
        }
        .animation(.easeOut(duration: 0.14), value: isOn)
    }
}
