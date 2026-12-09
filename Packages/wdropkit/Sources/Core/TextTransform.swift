import Foundation
import os

/// 右键「文本变换 ▸」（CB-26）：把条目的文字变换后粘贴，不改动原条目。
public enum TextTransform: CaseIterable, Sendable {
    /// 去除首尾空白。
    case trimWhitespace
    case uppercase
    case lowercase
    /// JSON 格式化：缩进两个空格。键的顺序和数字的写法保持原样。
    case formatJSON
    /// JSON 压缩：去掉字符串以外的空白。
    case minifyJSON
    case base64Encode
    /// Base64 解码：也接受 URL 安全的字母表、缺少的补位和换行。解码结果必须是 UTF-8 文字。
    case base64Decode
    /// URL 编码：只保留 RFC 3986 的非保留字符，其余按 UTF-8 百分号编码。
    case urlEncode
    case urlDecode
    /// 时间戳 ↔ 日期：整数（秒，12 位以上按毫秒）转为本地时间；日期转为秒数。
    case timestamp

    /// 变换后的文字；文字不符合要求（如不是合法的 JSON）时返回 nil。
    public func apply(to text: String, timeZone: TimeZone = .current) -> String? {
        switch self {
        case .trimWhitespace: text.trimmingCharacters(in: .whitespacesAndNewlines)
        case .uppercase: text.uppercased()
        case .lowercase: text.lowercased()
        case .formatJSON: Self.reformatJSON(text, pretty: true)
        case .minifyJSON: Self.reformatJSON(text, pretty: false)
        case .base64Encode: Data(text.utf8).base64EncodedString()
        case .base64Decode: Self.decodeBase64(text)
        case .urlEncode: text.addingPercentEncoding(withAllowedCharacters: Self.unreserved)
        case .urlDecode: text.removingPercentEncoding
        case .timestamp: Self.convertTimestamp(text.trimmingCharacters(in: .whitespacesAndNewlines), timeZone: timeZone)
        }
    }

    // MARK: - JSON

    /// 先确认是合法的 JSON，再逐个字节重新排版，不经过字典：字典会打乱键的顺序，数字也可能被改写（如 1.10 变成 1.1）。
    ///
    /// 按 UTF-8 字节处理，耗时和长度成正比：单条最大 20 MB（CB-06）约 0.2 s。JSON 的结构字符都是 ASCII，
    /// 多字节字符的每个字节都不小于 0x80，不会被当成结构字符。
    static func reformatJSON(_ text: String, pretty: Bool) -> String? {
        let formatted: String?? = text.utf8.withContiguousStorageIfAvailable { buffer in
            guard let base = buffer.baseAddress else { return nil }
            let data = Data(
                bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: buffer.count, deallocator: .none)
            guard (try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)) != nil else {
                return nil
            }
            return formatValidatedJSON(buffer, pretty: pretty)
        }
        if let formatted { return formatted }
        let bytes = Array(text.utf8)
        guard (try? JSONSerialization.jsonObject(with: Data(bytes), options: .fragmentsAllowed)) != nil else {
            return nil
        }
        return bytes.withUnsafeBufferPointer { formatValidatedJSON($0, pretty: pretty) }
    }

    private static func formatValidatedJSON(_ bytes: UnsafeBufferPointer<UInt8>, pretty: Bool) -> String {
        var output: [UInt8] = []
        output.reserveCapacity(pretty ? bytes.count * 2 : bytes.count)
        var depth = 0
        var isInString = false
        var isEscaped = false

        @inline(__always)
        func newline() {
            guard pretty else { return }
            output.append(UInt8(ascii: "\n"))
            if depth > 0 {
                output.append(contentsOf: repeatElement(UInt8(ascii: " "), count: depth * 2))
            }
        }

        let count = bytes.count
        var index = 0
        while index < count {
            let byte = bytes[index]
            index += 1
            if isInString {
                output.append(byte)
                if isEscaped {
                    isEscaped = false
                } else if byte == UInt8(ascii: "\\") {
                    isEscaped = true
                } else if byte == UInt8(ascii: "\"") {
                    isInString = false
                }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""):
                isInString = true
                output.append(byte)
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                output.append(byte)
                // 空的对象和数组写在一行
                var next = index
                while next < count, Self.isJSONWhitespace(bytes[next]) { next += 1 }
                if next < count,
                    bytes[next] == (byte == UInt8(ascii: "{") ? UInt8(ascii: "}") : UInt8(ascii: "]"))
                {
                    output.append(bytes[next])
                    index = next + 1
                } else {
                    depth += 1
                    newline()
                }
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                depth -= 1
                newline()
                output.append(byte)
            case UInt8(ascii: ","):
                output.append(byte)
                newline()
            case UInt8(ascii: ":"):
                output.append(byte)
                if pretty { output.append(UInt8(ascii: " ")) }
            case _ where Self.isJSONWhitespace(byte):
                break
            default:
                output.append(byte)
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    @inline(__always)
    private static func isJSONWhitespace(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\n")
            || byte == UInt8(ascii: "\r")
    }

    // MARK: - Base64 和 URL

    private static func decodeBase64(_ text: String) -> String? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count + 4)
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace { continue }
            guard scalar.isASCII else { return nil }
            let byte = UInt8(scalar.value)
            switch byte {
            case UInt8(ascii: "-"): bytes.append(UInt8(ascii: "+"))
            case UInt8(ascii: "_"): bytes.append(UInt8(ascii: "/"))
            default: bytes.append(byte)
            }
        }
        guard !bytes.isEmpty else { return nil }
        let padding = (4 - bytes.count % 4) % 4
        if padding > 0 {
            bytes.append(contentsOf: repeatElement(UInt8(ascii: "="), count: padding))
        }
        guard let data = Data(base64Encoded: Data(bytes)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// RFC 3986 的非保留字符。不能用 `CharacterSet.alphanumerics`：它包含中文等非 ASCII 的字母。
    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    // MARK: - 时间戳

    private struct FormatterKey: Hashable {
        let format: String
        let timeZoneID: String
    }

    private struct FormatterCache: @unchecked Sendable {
        var isoWithFraction: ISO8601DateFormatter?
        var isoStandard: ISO8601DateFormatter?
        var dateFormatters: [FormatterKey: DateFormatter] = [:]

        mutating func parseISO8601(_ text: String) -> Date? {
            if isoWithFraction == nil {
                let f = ISO8601DateFormatter()
                f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                isoWithFraction = f
            }
            if let date = isoWithFraction?.date(from: text) { return date }
            if isoStandard == nil {
                let f = ISO8601DateFormatter()
                f.formatOptions = .withInternetDateTime
                isoStandard = f
            }
            return isoStandard?.date(from: text)
        }

        mutating func formatter(format: String, timeZone: TimeZone) -> DateFormatter {
            let key = FormatterKey(format: format, timeZoneID: timeZone.identifier)
            if let cached = dateFormatters[key], cached.timeZone == timeZone {
                return cached
            }
            if dateFormatters.count > 64 {
                dateFormatters.removeAll(keepingCapacity: true)
            }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = timeZone
            formatter.dateFormat = format
            formatter.isLenient = false
            dateFormatters[key] = formatter
            return formatter
        }
    }

    private static let formatterCache = OSAllocatedUnfairLock(initialState: FormatterCache())
    private static let dateFormats = [
        "yyyy-MM-dd HH:mm:ss.SSS", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd",
        "yyyy/MM/dd HH:mm:ss", "yyyy/MM/dd HH:mm", "yyyy/MM/dd",
    ]

    private static func convertTimestamp(_ text: String, timeZone: TimeZone) -> String? {
        if let digits = text.wholeMatch(of: /-?(\d{1,16})/)?.output.1, let value = Int64(text) {
            // 12 位以上是毫秒：秒数要到公元 33658 年才有 12 位
            let isMilliseconds = digits.count >= 12
            let date = Date(timeIntervalSince1970: isMilliseconds ? Double(value) / 1_000 : Double(value))
            let format = isMilliseconds ? "yyyy-MM-dd HH:mm:ss.SSS" : "yyyy-MM-dd HH:mm:ss"
            return formatterCache.withLock { $0.formatter(format: format, timeZone: timeZone).string(from: date) }
        }
        guard let date = parseDate(text, timeZone: timeZone) else { return nil }
        return String(Int64(date.timeIntervalSince1970.rounded(.down)))
    }

    /// 常见的日期写法：ISO 8601（带时区），以及不带时区的本地时间。
    private static func parseDate(_ text: String, timeZone: TimeZone) -> Date? {
        formatterCache.withLock { cache in
            if let date = cache.parseISO8601(text) { return date }
            for format in dateFormats {
                if let date = cache.formatter(format: format, timeZone: timeZone).date(from: text) {
                    return date
                }
            }
            return nil
        }
    }
}
