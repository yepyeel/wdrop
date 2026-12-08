import Foundation
import Testing

@testable import Core

/// JV-11：分类服务每月的用量，按服务和本地日历的月份累计。
struct ClassificationUsageTests {
    private let database: AppDatabase
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }()

    init() throws {
        database = try AppDatabase.inMemory()
    }

    private func date(_ string: String) throws -> Date {
        try Date(string, strategy: .iso8601)
    }

    @Test func accumulatesRequestsAndTokens() throws {
        let now = try date("2026-11-02T10:00:00Z")
        try database.recordClassificationUsage(provider: "typeSafe", inputTokens: 120, at: now, calendar: calendar)
        try database.recordClassificationUsage(provider: "typeSafe", inputTokens: 80, at: now, calendar: calendar)

        let usage = try database.classificationUsage(provider: "typeSafe", in: now, calendar: calendar)
        #expect(usage == ClassificationUsage(requests: 2, inputTokens: 200))
    }

    /// 响应中没有 `usage` 时只计请求数，单独记下，不当作 0 tokens 混进统计。
    @Test func responsesWithoutUsageAreCountedSeparately() throws {
        let now = try date("2026-11-02T10:00:00Z")
        try database.recordClassificationUsage(provider: "typeSafe", inputTokens: 100, at: now, calendar: calendar)
        try database.recordClassificationUsage(provider: "typeSafe", inputTokens: nil, at: now, calendar: calendar)

        let usage = try database.classificationUsage(provider: "typeSafe", in: now, calendar: calendar)
        #expect(usage == ClassificationUsage(requests: 2, inputTokens: 100, unreportedRequests: 1))
    }

    /// 月份按本地日历划分：UTC 10 月 31 日 16:30 在上海已经是 11 月 1 日。
    @Test func monthsFollowTheLocalCalendar() throws {
        let october = try date("2026-10-31T15:30:00Z")
        let november = try date("2026-10-31T16:30:00Z")
        try database.recordClassificationUsage(provider: "typeSafe", inputTokens: 10, at: october, calendar: calendar)
        try database.recordClassificationUsage(provider: "typeSafe", inputTokens: 20, at: november, calendar: calendar)

        #expect(
            try database.classificationUsage(provider: "typeSafe", in: october, calendar: calendar).inputTokens == 10)
        #expect(
            try database.classificationUsage(provider: "typeSafe", in: november, calendar: calendar).inputTokens == 20)
        let december = try date("2026-12-01T00:00:00Z")
        #expect(try database.classificationUsage(provider: "typeSafe", in: december, calendar: calendar) == .init())
    }

    @Test func providersAreCountedSeparately() throws {
        let now = try date("2026-11-02T10:00:00Z")
        try database.recordClassificationUsage(provider: "typeSafe", inputTokens: 120, at: now, calendar: calendar)
        try database.recordClassificationUsage(provider: "other", inputTokens: 150, at: now, calendar: calendar)

        #expect(try database.classificationUsage(provider: "typeSafe", in: now, calendar: calendar).inputTokens == 120)
        #expect(try database.classificationUsage(provider: "other", in: now, calendar: calendar).inputTokens == 150)
    }

    /// 设置页打开时，新的请求立即反映到显示的用量上。
    @Test(.timeLimit(.minutes(1)))
    func observationFollowsNewRequests() async throws {
        let now = Date.now
        var values = database.observeClassificationUsage(provider: "typeSafe", in: now).makeAsyncIterator()
        #expect(try await values.next() == ClassificationUsage())

        try database.recordClassificationUsage(provider: "typeSafe", inputTokens: 42, at: now)

        #expect(try await values.next() == ClassificationUsage(requests: 1, inputTokens: 42))
    }
}
