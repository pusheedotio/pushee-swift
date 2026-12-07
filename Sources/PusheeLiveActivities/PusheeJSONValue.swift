import Foundation

/// Any JSON value. Used for the free-form `data` of `PusheeLiveActivityAttributes` and its content state, so a
/// Live Activity started or updated from the Pushee API can carry whatever fields the widget needs.
public enum PusheeJSONValue: Codable, Hashable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: PusheeJSONValue])
    case array([PusheeJSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([PusheeJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: PusheeJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .bool(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    // MARK: Accessors

    public var stringValue: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    public var doubleValue: Double? {
        if case let .number(value) = self { return value }
        return nil
    }

    /// The number as an `Int` when it has no fractional part.
    public var intValue: Int? {
        guard case let .number(value) = self, value.rounded() == value, abs(value) < 9.0e15 else { return nil }
        return Int(value)
    }

    public var boolValue: Bool? {
        if case let .bool(value) = self { return value }
        return nil
    }

    public var objectValue: [String: PusheeJSONValue]? {
        if case let .object(value) = self { return value }
        return nil
    }

    public var arrayValue: [PusheeJSONValue]? {
        if case let .array(value) = self { return value }
        return nil
    }

    public var isNull: Bool { self == .null }

    /// `value["key"]` on an object; nil for anything else or a missing key.
    public subscript(key: String) -> PusheeJSONValue? { objectValue?[key] }

    /// `value[0]` on an array; nil for anything else or an index out of range.
    public subscript(index: Int) -> PusheeJSONValue? {
        guard let array = arrayValue, array.indices.contains(index) else { return nil }
        return array[index]
    }
}

extension PusheeJSONValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension PusheeJSONValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
}

extension PusheeJSONValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) { self = .number(value) }
}

extension PusheeJSONValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension PusheeJSONValue: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: PusheeJSONValue...) { self = .array(elements) }
}

extension PusheeJSONValue: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, PusheeJSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

extension PusheeJSONValue: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) { self = .null }
}
