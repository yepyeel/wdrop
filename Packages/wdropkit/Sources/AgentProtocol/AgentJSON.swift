import Foundation

/// JSON values shared by MCP and the app's local bridge. Preserve integer request IDs exactly.
public enum AgentJSON: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([Self])
    case object([String: Self])

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() {
            self = .null
        } else if let bool = try? value.decode(Bool.self) {
            self = .bool(bool)
        } else if let integer = try? value.decode(Int64.self) {
            self = .integer(integer)
        } else if let number = try? value.decode(Double.self) {
            self = .number(number)
        } else if let string = try? value.decode(String.self) {
            self = .string(string)
        } else if let array = try? value.decode([Self].self) {
            self = .array(array)
        } else {
            self = .object(try value.decode([String: Self].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case .bool(let bool): try value.encode(bool)
        case .integer(let integer): try value.encode(integer)
        case .number(let number): try value.encode(number)
        case .string(let string): try value.encode(string)
        case .array(let array): try value.encode(array)
        case .object(let object): try value.encode(object)
        }
    }

    public var string: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var int: Int? {
        if case .integer(let value) = self { return Int(exactly: value) }
        return nil
    }

    public var object: [String: Self]? {
        if case .object(let value) = self { return value }
        return nil
    }

    public var array: [Self]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public subscript(key: String) -> Self? { object?[key] }

    var isRequestID: Bool {
        switch self {
        case .string, .integer: true
        default: false
        }
    }
}

extension AgentJSON: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension AgentJSON: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension AgentJSON: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: Self...) { self = .array(elements) }
}

extension AgentJSON: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, Self)...) {
        self = .object(Dictionary(uniqueKeysWithValues: elements))
    }
}
