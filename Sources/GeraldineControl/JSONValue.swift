import Foundation

/// A small, dependency-free JSON tree used by the control protocol and the CLI.
public enum JSONValue: Codable, Equatable, Sendable {
    case null, bool(Bool), int(Int), double(Double), string(String), array([JSONValue]), object([String: JSONValue])

    private static let integerObjCTypes: Set<CChar> = Set("cCsSiIlLqQ".utf8.map(CChar.init))

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        // Strings and objects dominate control JSON; Bool precedes Int precedes Double for numeric fidelity.
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Int.self) { self = .int(value) }
        else if let value = try? container.decode(Double.self) { self = .double(value) }
        else if let value = try? container.decode([String: JSONValue].self) { self = .object(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value") }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    public var stringValue: String? { if case .string(let value) = self { value } else { nil } }
    public var boolValue: Bool? { if case .bool(let value) = self { value } else { nil } }
    public var arrayValue: [JSONValue]? { if case .array(let value) = self { value } else { nil } }
    public var objectValue: [String: JSONValue]? { if case .object(let value) = self { value } else { nil } }
    public subscript(key: String) -> JSONValue? { objectValue?[key] }

    public var intValue: Int? {
        switch self {
        case .int(let value): value
        case .double(let value): Int(exactly: value)
        default: nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .int(let value): Double(value)
        case .double(let value): value
        default: nil
        }
    }

    /// Convert Foundation JSON objects into `JSONValue` for stored preference `Data`.
    public static func from(_ any: Any) -> JSONValue {
        switch any {
        case is NSNull:
            return .null
        case let value as NSNumber:
            // Inspect CFBoolean before numeric casts so 0/1 stay integers.
            if CFGetTypeID(value) == CFBooleanGetTypeID() { return .bool(value.boolValue) }
            let type = value.objCType
            // Keep Int(value.stringValue) so Int64.max stays exact and UInt64.max falls back to .double.
            if integerObjCTypes.contains(type.pointee), type.successor().pointee == 0,
               let integer = Int(value.stringValue) {
                return .int(integer)
            }
            return .double(value.doubleValue)
        case let value as String: return .string(value)
        case let value as [Any]: return .array(value.map(JSONValue.from))
        case let value as [String: Any]: return .object(value.mapValues(JSONValue.from))
        default: return .string(String(describing: any))
        }
    }

    /// Human-oriented rendering: unquoted strings, compact JSON for containers.
    public var displayString: String {
        switch self {
        case .null: "null"
        case .bool(let value): value ? "true" : "false"
        case .int(let value): String(value)
        case .double(let value): String(value)
        case .string(let value): value
        case .array, .object: JSONValue.encodeLine(self) ?? "null"
        }
    }

    public static func encodeLine(_ value: JSONValue) -> String? {
        (try? ControlCoding.compact.encode(value)).map { String(decoding: $0, as: UTF8.self) }
    }
}

/// Shared, configured-once coders (safe to use concurrently after setup).
public enum ControlCoding {
    public static let compact = encoder(pretty: false)
    public static let pretty = encoder(pretty: true)
    public static let decoder = JSONDecoder()

    private static func encoder(pretty: Bool) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty
            ? [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
            : [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
