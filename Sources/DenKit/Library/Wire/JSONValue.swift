import Foundation

/// Any JSON value, kept as it came, so a row's fields this build doesn't know survive a decode and re-encode
/// (den-spec wire/library-v2.md §6: an older client must not erase what a newer one added).
public enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let number = try? container.decode(Double.self) {
            self = .number(number)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
        } else {
            self = .object(try container.decode([String: JSONValue].self))
        }
    }

    /// `data` read as one JSON value, as `JSONDecoder` would decode it, about five times faster: `init(from:)` finds
    /// each value's kind by failed decode attempts — four thrown errors for every object — and a whole stored library
    /// decoded that way was 0.4 s of a Mac's CPU, twice that on an Apple TV, before the first sync could start.
    static func parse(_ data: Data) throws -> JSONValue {
        try JSONValue(parsed: JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed))
    }

    /// Told apart by Core Foundation type, and an array or object walked as the Foundation collection it is:
    /// casting each to `[Any]` or `[String: Any]` first bridged the whole collection into a Swift copy only to map
    /// it into another, and was four fifths of the cost of opening a library's remembered rows.
    private init(parsed value: Any) throws {
        let object = value as AnyObject
        switch CFGetTypeID(object) {
        case CFBooleanGetTypeID():
            // `true` and `false` arrive as the CFBoolean singletons, which also bridge to numbers.
            self = .bool((object as! NSNumber).boolValue)   // swiftlint:disable:this force_cast
        case CFNumberGetTypeID():
            self = .number((object as! NSNumber).doubleValue)   // swiftlint:disable:this force_cast
        case CFStringGetTypeID():
            self = .string(object as! String)   // swiftlint:disable:this force_cast
        case CFArrayGetTypeID():
            let array = object as! NSArray   // swiftlint:disable:this force_cast
            var values: [JSONValue] = []
            values.reserveCapacity(array.count)
            for element in array { values.append(try JSONValue(parsed: element)) }
            self = .array(values)
        case CFDictionaryGetTypeID():
            let dictionary = object as! NSDictionary   // swiftlint:disable:this force_cast
            var values = [String: JSONValue](minimumCapacity: dictionary.count)
            for (key, element) in dictionary {
                guard let key = key as? String else { throw Self.notJSON(key) }
                values[key] = try JSONValue(parsed: element)
            }
            self = .object(values)
        case CFNullGetTypeID():
            self = .null
        default:
            throw Self.notJSON(value)
        }
    }

    private static func notJSON(_ value: Any) -> DecodingError {
        .dataCorrupted(.init(codingPath: [], debugDescription: "not a JSON value: \(type(of: value))"))
    }

    /// This value as JSON text, the inverse of `parse` and as `JSONEncoder` would write it, through
    /// `JSONSerialization` rather than one `Encodable` call per value. Throws for a number JSON can't hold.
    func serialized() throws -> Data {
        let object = foundation
        guard JSONSerialization.isValidJSONObject(object) else {
            throw EncodingError.invalidValue(self, .init(codingPath: [], debugDescription: "not finite JSON"))
        }
        return try JSONSerialization.data(withJSONObject: object)
    }

    private var foundation: Any {
        switch self {
        case .null: NSNull()
        case .bool(let bool): bool
        case .number(let number): number
        case .string(let string): string
        case .array(let array): array.map(\.foundation)
        case .object(let object): object.mapValues(\.foundation)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let bool): try container.encode(bool)
        case .number(let number): try container.encode(number)
        case .string(let string): try container.encode(string)
        case .array(let array): try container.encode(array)
        case .object(let object): try container.encode(object)
        }
    }
}
