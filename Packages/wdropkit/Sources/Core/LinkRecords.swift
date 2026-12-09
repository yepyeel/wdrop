import Foundation
import GRDB

/// 链接的网页标题和网站图标（CB-09、D-37）。队列由查询得出，保存在数据库中，App 重启后继续。
extension AppDatabase {
    /// 等待获取标题的链接：
    /// - 打开「获取链接标题」之后放进来的、没有删除的链接；
    /// - 敏感内容不访问：网址中可能带着令牌（CB-15）；
    /// - 被忽略 App 中的条目不访问（PRD-03 §8）。
    private static func needsLinkMetadata(since: Date, ignoredApps: Set<String>) -> QueryInterfaceRequest<Item> {
        Item.filter(
            Item.Columns.kind == ItemKind.link.rawValue && Item.Columns.linkFetchedAt == nil
                && Item.Columns.deletedAt == nil && !Item.Columns.isSensitive
                // D-46、D-90：粘贴移到最前、钉住都会改 createdAt，判断时用放进来的时间：开启之前的链接不能因此被访问
                && (Item.Columns.addedAt ?? Item.Columns.createdAt) >= since
        )
        // 没有来源的条目也要保留：NOT IN 遇到 NULL 不成立
        .filter(Item.Columns.sourceApp == nil || !ignoredApps.contains(Item.Columns.sourceApp))
    }

    /// 最新的在前：刚复制的链接先有标题。
    public func linksNeedingMetadata(since: Date, ignoredApps: Set<String> = [], limit: Int) throws -> [Item] {
        try writer.read { db in
            try Self.needsLinkMetadata(since: since, ignoredApps: ignoredApps)
                .order(Item.Columns.createdAt.desc, Item.Columns.rowID.desc)
                .limit(limit)
                .fetchAll(db)
        }
    }

    /// CB-09、D-36：请求前重查单个条目，不能使用批次查询时已经过期的敏感状态、删除状态或来源。
    public func linkNeedingMetadata(id: Item.ID, since: Date, ignoredApps: Set<String> = []) throws -> Item? {
        try writer.read { db in
            try Self.needsLinkMetadata(since: since, ignoredApps: ignoredApps)
                .filter(Item.Columns.id == id)
                .fetchOne(db)
        }
    }

    /// 等待获取标题的链接数；数据库变化时给出新的值。
    public func observeLinkMetadataBacklog(since: Date, ignoredApps: Set<String> = []) -> AsyncValueObservation<Int> {
        ValueObservation.trackingConstantRegion { db in
            try Self.needsLinkMetadata(since: since, ignoredApps: ignoredApps).fetchCount(db)
        }
        .removeDuplicates()
        .values(in: writer, bufferingPolicy: .bufferingNewest(1))
    }

    /// 写回网页标题，取不到时只记下获取过。标题只替换原来的网址：用户改过的名称不覆盖。
    /// 网址仍在 `searchText` 中，全文索引由触发器同步，标题和网址都能搜到。
    public func saveLinkTitle(_ title: String?, for id: Item.ID, at date: Date = .now) throws {
        try writer.write { db in
            guard
                let item = try Item.filter(Item.Columns.id == id && Item.Columns.linkFetchedAt == nil).fetchOne(db),
                item.deletedAt == nil, !item.isSensitive
            else { return }
            var assignments = [Item.Columns.linkFetchedAt.set(to: date)]
            if let title, !title.isEmpty, !item.isRenamed, item.searchText.hasPrefix(item.title) {
                assignments.append(Item.Columns.title.set(to: title))
            }
            try Item.filter(Item.Columns.id == id).updateAll(db, assignments)
        }
    }

    // MARK: - 网站图标

    /// 网站图标的版本；预览缓存核对是否已更新或删除，不读取图片数据（CB-09）。
    public func siteIconFetchedAt(for host: String) throws -> Date? {
        try writer.read { db in
            try Date.fetchOne(db, sql: "SELECT fetchedAt FROM siteIcon WHERE host = ?", arguments: [host])
        }
    }

    /// CB-09：只查询图标时间戳与是否存在有效数据，避免检查 7/30 天 TTL 时读取整份 PNG BLOB。
    public func siteIconFreshness(for host: String) throws -> (hasIcon: Bool, fetchedAt: Date)? {
        try writer.read { db in
            try Row.fetchOne(
                db, sql: "SELECT length(data) > 0 AS hasIcon, fetchedAt FROM siteIcon WHERE host = ?",
                arguments: [host]
            ).map { ($0["hasIcon"], $0["fetchedAt"]) }
        }
    }

    /// 网站图标（缩小后的 PNG）。没有获取过时返回 nil；获取过但网站没有可用的图标时返回空的数据。
    public func siteIcon(for host: String) throws -> (data: Data, fetchedAt: Date)? {
        try writer.read { db in
            try Row.fetchOne(db, sql: "SELECT data, fetchedAt FROM siteIcon WHERE host = ?", arguments: [host])
                .map { ($0["data"], $0["fetchedAt"]) }
        }
    }

    /// 保存网站图标；`data` 为空表示网站没有可用的图标。
    public func saveSiteIcon(_ data: Data, for host: String, at date: Date = .now) throws {
        try writer.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO siteIcon (host, data, fetchedAt) VALUES (?, ?, ?)",
                arguments: [host, data, date])
        }
    }

    /// 删除不再有链接用到的网站图标：清空或清理剪贴板记录后，不留下访问过哪些网站的痕迹（D-13）。
    static func deleteUnusedSiteIcons(in db: Database) throws {
        try db.execute(
            sql: """
                DELETE FROM siteIcon WHERE NOT EXISTS (
                    SELECT 1 FROM item WHERE kind = 'link' AND instr(lower(searchText), '://' || siteIcon.host) > 0
                )
                """)
    }
}
