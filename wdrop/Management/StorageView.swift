import AppKit
import Combine
import Core
import GRDB
import OSLog
import Storage
import SwiftUI

/// 存储页面（MW-04、ST-53）：总占用，按区域和类型统计，最大的条目，清理建议（闲置的暂存、最近删除）。
/// 是设置中的一页，用和其他设置页一样的表单（D-61）。
struct StorageView: View {
    /// 清理建议中，暂存条目多久没用过算闲置：暂存闲置清理的最短选项。
    static let idleShelfInterval: TimeInterval = 86_400

    let model: ManagementModel
    @State private var usage: StorageUsage?
    @State private var disk = DiskUsageModel()
    @State private var diskRefreshID = UUID()

    private struct DiskRequest: Equatable {
        let generation: Int
        let refreshID: UUID
    }

    var body: some View {
        SettingsForm(.storage) {
            // SH-11、D-97：只卸载本页的统计内容，让 LargestItemRow 的图片状态随之释放；
            // 保留整个设置视图的身份，不影响其他设置页未保存的输入。
            if !model.isContentReleased, let usage, let disk = disk.usage {
                SettingsSection {
                    DiskSummary(disk: disk)
                } footer: {
                    Text(
                        "Clipboard history is saved in the database. Copies cloned on the same disk may take up less space than shown."
                    )
                }
                SettingsSection("Suggestions") {
                    Suggestions(usage: usage, cacheBytes: disk.clearableCache, model: model)
                } accessory: {
                    // D-61：清理规则在设置 →「暂存与库」
                    Button("Change Cleanup Rules") { model.section = .settings(.shelfAndLibrary) }
                        .buttonStyle(.link)
                }
                SettingsSection("By Area") {
                    // 比例条以占用最多的区域为满格，各行之间可以直接比较
                    let largest = usage.areas.values.map(\.bytes).max() ?? 0
                    ForEach(StorageUsage.Area.allCases, id: \.self) { area in
                        let bucket = usage.areas[area] ?? .init()
                        UsageRow(
                            title: Text(area.title), systemImage: area.systemImage, count: bucket.count,
                            bytes: bucket.bytes, largest: largest)
                    }
                }
                if !usage.kinds.isEmpty {
                    SettingsSection("By Type") {
                        let largest = usage.kinds.values.map(\.bytes).max() ?? 0
                        ForEach(usage.kinds.sorted { $0.value.bytes > $1.value.bytes }, id: \.key) { kind, bucket in
                            UsageRow(
                                title: Text(kind.title), systemImage: kind.systemImage, count: bucket.count,
                                bytes: bucket.bytes, largest: largest)
                        }
                    }
                }
                if !usage.largest.isEmpty {
                    SettingsSection("Largest Items") {
                        ForEach(usage.largest) { row in
                            LargestItemRow(row: row, model: model)
                        }
                    }
                }
            } else if !model.isContentReleased {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.top, 40)
            }
        }
        .task(id: model.contentGeneration) {
            guard model.isWindowOpen, !model.isContentReleased else { return }
            await observe()
        }
        .task(id: DiskRequest(generation: model.contentGeneration, refreshID: diskRefreshID)) {
            guard model.isWindowOpen, !model.isContentReleased else { return }
            await disk.refresh(model.library)
        }
        .onChange(of: model.isContentReleased) {
            if model.isContentReleased { usage = nil }
        }
        .onReceive(
            NotificationCenter.default.publisher(for: Library.didCleanUp, object: model.database.writer)
                .receive(on: RunLoop.main)
        ) { _ in
            diskRefreshID = UUID()
        }
    }

    /// 数据库变化时重新统计，并重新读取磁盘上各个目录的大小。
    private func observe() async {
        let library = model.library
        let generation = model.contentGeneration
        let idleBefore = Date.now.addingTimeInterval(-Self.idleShelfInterval)
        do {
            for try await usage in library.database.observeStorageUsage(idleShelfBefore: idleBefore) {
                guard !Task.isCancelled, model.isWindowOpen, !model.isContentReleased,
                    generation == model.contentGeneration
                else { return }
                self.usage = usage
                diskRefreshID = UUID()
            }
        } catch is CancellationError {
        } catch {
            Logger(subsystem: AppInfo.bundleIdentifier, category: "Management")
                .error("observe storage usage failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// 总占用和组成：数据库、内容库中的文件、缓存。
private struct DiskSummary: View {
    let disk: DiskUsage

    private var parts: [(title: LocalizedStringKey, bytes: Int64, color: Color)] {
        [
            ("Database", disk.database, .accentColor),
            ("Library Files", disk.content, .indigo),
            ("Cache", disk.cache, .gray),
        ]
    }

    private static let barSpacing: CGFloat = 2

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(disk.total, format: .byteCount(style: .file))
                .font(.system(size: 30, weight: .semibold, design: .rounded))
                .monospacedDigit()
            GeometryReader { proxy in
                // 各段之间留一条缝，太小的部分也至少显示成一个圆点
                let shown = parts.filter { $0.bytes > 0 }
                let available = proxy.size.width - Self.barSpacing * CGFloat(max(shown.count - 1, 0))
                HStack(spacing: Self.barSpacing) {
                    ForEach(shown.indices, id: \.self) { index in
                        Capsule()
                            .fill(shown[index].color)
                            .frame(width: max(proxy.size.height, available * fraction(of: shown[index].bytes)))
                    }
                }
                .frame(width: proxy.size.width, alignment: .leading)
                .background(Color.primary.opacity(0.06), in: Capsule())
                .clipShape(Capsule())
            }
            .frame(height: 10)
            .accessibilityHidden(true)
            HStack(spacing: 16) {
                ForEach(parts.indices, id: \.self) { index in
                    let part = parts[index]
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2.5).fill(part.color).frame(width: 8, height: 8)
                        Text(part.title)
                        Text(part.bytes, format: .byteCount(style: .file))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
            .font(.system(size: 12))
        }
        .padding(.vertical, 5)
    }

    private func fraction(of bytes: Int64) -> CGFloat {
        disk.total > 0 ? CGFloat(bytes) / CGFloat(disk.total) : 0
    }
}

/// 清理建议（ST-53、U-08）：最近删除可以清空；暂存中一天没用过、占用空间的条目可以移除；缩略图与导出缓存可随时清理。
private struct Suggestions: View {
    let usage: StorageUsage
    let cacheBytes: Int64
    let model: ManagementModel

    var body: some View {
        let deleted = usage.areas[.recentlyDeleted] ?? .init()
        if deleted.count == 0, usage.idleShelf.count == 0, cacheBytes == 0 {
            SettingsRow("Nothing to clean up", icon: "checkmark")
        }
        if deleted.count > 0 {
            SuggestionRow(
                title: "Recently Deleted",
                detail:
                    "^[\(deleted.count) item](inflect: true) · \(deleted.bytes.formatted(.byteCount(style: .file))). Items are deleted permanently after the time set in Settings.",
                systemImage: "trash", actionTitle: "Empty"
            ) {
                model.actions.emptyRecentlyDeleted()
            }
        }
        if usage.idleShelf.count > 0 {
            let ids = usage.idleShelfIDs
            SuggestionRow(
                title: "Idle Shelf Items",
                detail:
                    "^[\(usage.idleShelf.count) item](inflect: true) not used in the last day · \(usage.idleShelf.bytes.formatted(.byteCount(style: .file)))",
                systemImage: "tray", actionTitle: "Remove"
            ) {
                model.actions.removeFromShelf(ids)
            }
        }
        if cacheBytes > 0 {
            SuggestionRow(
                title: "Cache",
                detail:
                    "\(cacheBytes.formatted(.byteCount(style: .file))) of thumbnails and expired exports. Active exports are kept, and thumbnails rebuild automatically.",
                systemImage: "sparkles", actionTitle: "Clear Cache"
            ) {
                model.clearCache()
            }
        }
    }
}

private struct SuggestionRow: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    let systemImage: String
    let actionTitle: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        SettingsRow(title: Text(title), description: Text(detail), icon: systemImage) {
            Button(actionTitle, action: action)
        }
    }
}

private struct UsageRow: View {
    let title: Text
    let systemImage: String
    let count: Int
    let bytes: Int64
    /// 同一组中占用最多的一项，比例条以它为满格。
    let largest: Int64

    var body: some View {
        SettingsRow(icon: systemImage) {
            HStack(spacing: 6) {
                title
                Text("^[\(count) item](inflect: true)")
                    .settingsDescription()
            }
        } control: {
            Capsule()
                .fill(Color.primary.opacity(0.06))
                .frame(width: 96, height: 6)
                .overlay(alignment: .leading) {
                    if bytes > 0, largest > 0 {
                        Capsule()
                            .fill(Color.accentColor)
                            .frame(width: max(6, 96 * CGFloat(bytes) / CGFloat(largest)))
                    }
                }
                .accessibilityHidden(true)
            Text(bytes, format: .byteCount(style: .file))
                .monospacedDigit()
                .frame(minWidth: 72, alignment: .trailing)
        }
    }
}

/// U-08：占用空间最大的条目，点击直接查看预览，右键可查看或删除。
private struct LargestItemRow: View {
    let row: ItemRow
    let model: ManagementModel
    @State private var isHovering = false

    var body: some View {
        Button {
            model.quickLook(row.item)
        } label: {
            HStack(spacing: 10) {
                ItemIcon(item: row.item, previews: model.previews)
                    .frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: row.item.displayTitle)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(area.title)
                        .settingsDescription()
                }
                Spacer(minLength: 12)
                if isHovering {
                    Image(systemName: "eye")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Text(row.size, format: .byteCount(style: .file))
                    .monospacedDigit()
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(Text("View Item"))
        .contextMenu {
            Button("View Item", systemImage: "eye") { model.quickLook(row.item) }
            Divider()
            if row.item.deletedAt != nil {
                Button("Restore") { model.perform(.restore([row.item])) }
                Button("Delete Permanently", role: .destructive) { model.perform(.delete([row.item])) }
            } else {
                Button(row.item.zone == .library ? "Move to Recently Deleted" : "Delete", role: .destructive) {
                    model.perform(.delete([row.item]))
                }
            }
        }
    }

    private var area: StorageUsage.Area {
        if row.item.deletedAt != nil { return .recentlyDeleted }
        switch row.item.zone {
        case .clipboard: return .clipboard
        case .shelf: return .shelf
        case .library: return .library
        }
    }
}

extension StorageUsage.Area {
    var title: LocalizedStringResource {
        switch self {
        case .clipboard: LocalizedStringResource("area.clipboard", defaultValue: "Clipboard History")
        case .shelf: LocalizedStringResource("area.shelf", defaultValue: "Shelf")
        case .library: LocalizedStringResource("area.library", defaultValue: "Library")
        case .recentlyDeleted: LocalizedStringResource("area.recentlyDeleted", defaultValue: "Recently Deleted")
        }
    }

    var systemImage: String {
        switch self {
        case .clipboard: "doc.on.clipboard"
        case .shelf: "tray"
        case .library: "archivebox"
        case .recentlyDeleted: "trash"
        }
    }
}
