import AgentProtocol
import Foundation

struct AgentArguments {
    let values: [String: AgentJSON]

    init(_ values: [String: AgentJSON]) { self.values = values }

    func string(_ key: String) throws -> String? {
        guard let value = values[key] else { return nil }
        guard let string = value.string else { throw AgentToolError.invalidArgument }
        return string
    }

    func strings(_ key: String) throws -> [String]? {
        guard let value = values[key] else { return nil }
        guard let array = value.array else { throw AgentToolError.invalidArgument }
        return try array.map { element in
            guard let string = element.string else { throw AgentToolError.invalidArgument }
            return string
        }
    }

    func int(_ key: String, default fallback: Int, range: ClosedRange<Int>) throws -> Int {
        guard let value = values[key] else { return fallback }
        guard let integer = value.int, range.contains(integer) else { throw AgentToolError.invalidArgument }
        return integer
    }

    func id(_ key: String) throws -> UUID? {
        try parse(key, with: UUID.init(uuidString:))
    }

    func requiredID(_ key: String) throws -> UUID {
        guard let id = try id(key) else { throw AgentToolError.invalidArgument }
        return id
    }

    func date(_ key: String) throws -> Date? {
        try parse(key) { value in
            let formatter = ISO8601DateFormatter()
            if let date = formatter.date(from: value) { return date }
            formatter.formatOptions.insert(.withFractionalSeconds)
            return formatter.date(from: value)
        }
    }

    func parse<T>(_ key: String, with transform: (String) -> T?) throws -> T? {
        guard let value = try string(key) else { return nil }
        guard let converted = transform(value) else { throw AgentToolError.invalidArgument }
        return converted
    }
}
