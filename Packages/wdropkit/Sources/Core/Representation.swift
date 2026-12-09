import Foundation
import GRDB

/// 剪贴板条目保存的一种格式（CB-03）。粘贴时按原来的顺序全部写回剪贴板，例如同时还原 RTF 和纯文本。
public struct Representation: Codable, Equatable, Sendable {
    /// 还没有写入数据库的一种格式。
    public struct Content: Equatable, Sendable {
        /// 剪贴板中的第几项（`NSPasteboardItem`）。一次复制多个文件时有多项。
        public var itemIndex: Int
        /// 格式的类型标识，如 `public.utf8-plain-text`。
        public var type: String
        public var data: Data

        public init(itemIndex: Int, type: String, data: Data) {
            self.itemIndex = itemIndex
            self.type = type
            self.data = data
        }
    }

    /// 不含 `data` BLOB 的表示元数据，供预览与 OCR 先按类型与长度筛选再按需加载单份数据。
    public struct Metadata: Equatable, Sendable {
        public let itemIndex: Int
        public let position: Int
        public let type: String
        public let byteCount: Int

        public init(itemIndex: Int, position: Int, type: String, byteCount: Int) {
            self.itemIndex = itemIndex
            self.position = position
            self.type = type
            self.byteCount = byteCount
        }
    }

    public var itemRowID: Int64
    public var itemIndex: Int
    /// 同一项中的第几种格式，越靠前越优先。
    public var position: Int
    public var type: String
    public var data: Data

    /// 按顺序编号；同一项中的格式保持原来的先后。
    static func make(_ contents: [Content], itemRowID: Int64) -> [Representation] {
        var positions: [Int: Int] = [:]
        return contents.map { content in
            let position = positions[content.itemIndex, default: 0]
            positions[content.itemIndex] = position + 1
            return Representation(
                itemRowID: itemRowID, itemIndex: content.itemIndex, position: position, type: content.type,
                data: content.data)
        }
    }

    public var content: Content {
        Content(itemIndex: itemIndex, type: type, data: data)
    }

    /// `public.utf16-plain-text` 无 BOM 时按本机字节序解码；`public.utf16-external-plain-text`（`external: true`）无 BOM 时按 Apple UTI 规范使用大端序。
    public static func decodeUTF16(_ data: Data, external: Bool = false) -> String? {
        if data.count >= 2 {
            let b0 = data[data.startIndex]
            let b1 = data[data.index(after: data.startIndex)]
            if (b0 == 0xFE && b1 == 0xFF) || (b0 == 0xFF && b1 == 0xFE) {
                return String(data: data, encoding: .utf16)
            }
        }
        if external {
            return String(data: data, encoding: .utf16BigEndian)
        }
        #if _endian(little)
            return String(data: data, encoding: .utf16LittleEndian)
        #else
            return String(data: data, encoding: .utf16BigEndian)
        #endif
    }

    /// 解码 `public.plain-text`（优先 UTF-8，否则交由系统自动识别编码）。
    public static func decodePlainText(_ data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        var decoded: NSString?
        NSString.stringEncoding(
            for: data, encodingOptions: [.allowLossyKey: false], convertedString: &decoded,
            usedLossyConversion: nil)
        return decoded as String?
    }

    /// 解码 `public.url` 中的非文件网址（例如 `NSURL` 写入剪贴板的 `https://...`）；文件 URL 由文件链路单独处理。
    public static func decodeNonFileURL(_ data: Data) -> String? {
        guard let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty
        else { return nil }
        if raw.count >= 5, raw.prefix(5).caseInsensitiveCompare("file:") == .orderedSame {
            return nil
        }
        return raw
    }
}

extension Representation: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "representation"

    public enum Columns {
        public static let itemRowID = Column(CodingKeys.itemRowID)
        public static let itemIndex = Column(CodingKeys.itemIndex)
        public static let position = Column(CodingKeys.position)
        static let type = Column(CodingKeys.type)
        static let data = Column(CodingKeys.data)
    }
}

extension AppDatabase {
    /// SH-20：预览已知格式（如 RTF）时，只读取第一份匹配的数据。
    public func firstRepresentationData(of id: Item.ID, type: String) throws -> Data? {
        try writer.read { db in
            try Self.orderedRepresentations(of: id)
                .filter(Representation.Columns.type == type)
                .select(Representation.Columns.data, as: Data.self)
                .fetchOne(db)
        }
    }

    /// SH-20：只读取条目各剪贴板表示的 `itemIndex` 与 `type`（不读取 `data` 列），用于轻量判断多段文字。
    public func representationTypes(ofItemID id: Item.ID) throws -> [(itemIndex: Int, type: String)] {
        typealias Columns = Representation.Columns
        return try writer.read { db in
            let rows = try Row.fetchAll(db, Self.orderedRepresentations(of: id).select(Columns.itemIndex, Columns.type))
            return rows.map { ($0[Columns.itemIndex], $0[Columns.type]) }
        }
    }

    /// SH-20：图片可能有多种类型。先按原顺序检查类型，再在同一次读取中取选中的数据。
    public func firstRepresentationData(
        of id: Item.ID, matchingType matches: @Sendable (String) -> Bool
    ) throws -> Data? {
        try writer.read { db in
            try Self.firstRepresentation(of: id, matchingType: matches, in: db)?.data
        }
    }

    /// SH-20、SE-07：在同一个只读事务快照内先读取轻量元数据（不含大 BLOB），再按需读取被选中的单份 `data`。
    /// 字节数不超过 `inlineByteLimit` 的小型表示在同一次查询中内联带回（单次 SQL 往返），避免额外往返；
    /// 更大的 BLOB（例如 20 MB 图片或超大 HTML）仅在 `loadData` 显式选中时才按主键延迟读取。
    public func withRepresentationSnapshot<Result: Sendable>(
        of id: Item.ID,
        inlineByteLimit: Int = 32 * 1_024,
        _ body:
            @Sendable (
                _ item: Item,
                _ metadata: [Representation.Metadata],
                _ loadData: (_ itemIndex: Int, _ position: Int) throws -> Data?
            ) throws -> Result
    ) throws -> Result? {
        try writer.read { db in
            guard let item = try Item.filter(Item.Columns.id == id).fetchOne(db),
                let rowID = item.rowID
            else { return nil }
            var metadata: [Representation.Metadata] = []
            var inlineData: [Int64: Data] = [:]
            if inlineByteLimit > 0 {
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT itemIndex, position, type, length(data) AS byteCount,
                            CASE WHEN length(data) <= ? THEN data ELSE NULL END AS inlineData
                        FROM "representation" WHERE itemRowID = ?
                        ORDER BY itemIndex, position
                        """,
                    arguments: [inlineByteLimit, rowID])
                metadata.reserveCapacity(rows.count)
                for row in rows {
                    let itemIndex: Int = row["itemIndex"]
                    let position: Int = row["position"]
                    let type: String = row["type"]
                    let byteCount: Int = row["byteCount"]
                    metadata.append(
                        Representation.Metadata(
                            itemIndex: itemIndex, position: position, type: type, byteCount: byteCount))
                    if let data: Data = row["inlineData"] {
                        let key = (Int64(itemIndex) << 32) | Int64(UInt32(truncatingIfNeeded: position))
                        inlineData[key] = data
                    }
                }
            } else {
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT itemIndex, position, type, length(data) AS byteCount
                        FROM "representation" WHERE itemRowID = ?
                        ORDER BY itemIndex, position
                        """,
                    arguments: [rowID])
                metadata = rows.map {
                    Representation.Metadata(
                        itemIndex: $0["itemIndex"],
                        position: $0["position"],
                        type: $0["type"],
                        byteCount: $0["byteCount"])
                }
            }
            var loadStatement: Statement?
            return try body(item, metadata) { itemIndex, position in
                let key = (Int64(itemIndex) << 32) | Int64(UInt32(truncatingIfNeeded: position))
                if let cached = inlineData[key] {
                    return cached
                }
                let statement: Statement
                if let existing = loadStatement {
                    statement = existing
                } else {
                    statement = try db.cachedStatement(
                        sql:
                            #"SELECT data FROM "representation" WHERE itemRowID = ? AND itemIndex = ? AND position = ?"#
                    )
                    loadStatement = statement
                }
                return try Data.fetchOne(statement, arguments: [rowID, itemIndex, position])
            }
        }
    }

    package static func firstRepresentation(
        of id: Item.ID, matchingType matches: (String) -> Bool, in db: Database
    ) throws -> Representation? {
        typealias Columns = Representation.Columns
        let ordered = Self.orderedRepresentations(of: id)
        let formats = try Row.fetchCursor(db, ordered.select(Columns.itemIndex, Columns.position, Columns.type))
        while let format = try formats.next() {
            guard matches(format[Columns.type]) else { continue }
            let itemIndex: Int = format[Columns.itemIndex]
            let position: Int = format[Columns.position]
            return try ordered.filter(Columns.itemIndex == itemIndex && Columns.position == position).fetchOne(db)
        }
        return nil
    }

    private static func orderedRepresentations(of id: Item.ID) -> QueryInterfaceRequest<Representation> {
        // 用稳定 ID 定位条目，避免过期的卡片读到复用同一整数主键的另一条记录。
        Representation
            .filter(sql: "itemRowID = (SELECT rowID FROM item WHERE id = ?)", arguments: [id])
            .order(Representation.Columns.itemIndex, Representation.Columns.position)
    }
}
