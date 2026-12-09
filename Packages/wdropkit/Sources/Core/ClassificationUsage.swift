import Foundation
import GRDB

/// JV-11：分类服务一个月的用量，来自响应中的 `usage`。只在本机累计，不向服务查询账单。
public struct ClassificationUsage: Equatable, Sendable {
    /// 成功的请求数，包括测试连接。
    public var requests = 0
    /// 服务报告的输入 tokens。
    public var inputTokens = 0
    /// 响应中没有 `usage` 的请求：它们的用量没有计入 `inputTokens`。
    public var unreportedRequests = 0

    public init(requests: Int = 0, inputTokens: Int = 0, unreportedRequests: Int = 0) {
        self.requests = requests
        self.inputTokens = inputTokens
        self.unreportedRequests = unreportedRequests
    }
}

extension AppDatabase {
    /// 每个服务每月一行。月份按记录时的本地日历划分，跨时区后也不改写已有的统计。
    static func createClassificationUsageTable(_ db: Database) throws {
        try db.create(table: "classificationUsage") { t in
            t.column("month", .text).notNull()
            t.column("provider", .text).notNull()
            t.column("requests", .integer).notNull().defaults(to: 0)
            t.column("inputTokens", .integer).notNull().defaults(to: 0)
            t.column("unreportedRequests", .integer).notNull().defaults(to: 0)
            t.primaryKey(["month", "provider"])
        }
    }

    /// 如 `2026-11`。
    static func usageMonth(of date: Date, calendar: Calendar) -> String {
        let components = calendar.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", components.year ?? 0, components.month ?? 0)
    }

    /// JV-11：记下一次成功请求的用量。请求已经计费，调用方不应因为条目被取消或保存失败而跳过。
    public func recordClassificationUsage(
        provider: String, inputTokens: Int?, at date: Date = .now, calendar: Calendar = .current
    ) throws {
        let month = Self.usageMonth(of: date, calendar: calendar)
        try writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO classificationUsage (month, provider, requests, inputTokens, unreportedRequests)
                    VALUES (?, ?, 1, ?, ?)
                    ON CONFLICT (month, provider) DO UPDATE SET
                        requests = requests + 1,
                        inputTokens = inputTokens + excluded.inputTokens,
                        unreportedRequests = unreportedRequests + excluded.unreportedRequests
                    """,
                arguments: [month, provider, max(inputTokens ?? 0, 0), inputTokens == nil ? 1 : 0])
        }
    }

    /// JV-11：`date` 所在月份的累计用量。
    public func classificationUsage(
        provider: String, in date: Date = .now, calendar: Calendar = .current
    ) throws -> ClassificationUsage {
        let month = Self.usageMonth(of: date, calendar: calendar)
        return try writer.read { db in try Self.classificationUsage(provider: provider, month: month, in: db) }
    }

    /// JV-11：设置页打开时持续显示，每次请求成功后更新。
    public func observeClassificationUsage(
        provider: String, in date: Date = .now, calendar: Calendar = .current
    ) -> AsyncValueObservation<ClassificationUsage> {
        let month = Self.usageMonth(of: date, calendar: calendar)
        return ValueObservation.trackingConstantRegion { db in
            try Self.classificationUsage(provider: provider, month: month, in: db)
        }
        .removeDuplicates()
        .values(in: writer)
    }

    private static func classificationUsage(provider: String, month: String, in db: Database) throws
        -> ClassificationUsage
    {
        guard
            let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT requests, inputTokens, unreportedRequests FROM classificationUsage
                    WHERE month = ? AND provider = ?
                    """,
                arguments: [month, provider])
        else { return ClassificationUsage() }
        return ClassificationUsage(
            requests: row["requests"], inputTokens: row["inputTokens"], unreportedRequests: row["unreportedRequests"])
    }
}
