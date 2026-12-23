import Foundation

/// One setting in the record log's settings rows (den-spec library-v2 §3). Covers the property-list types the
/// app's `UserDefaults`-backed settings actually use; tagged encoding so Bool never decodes as Int.
public enum ConfigValue: Equatable, Sendable {
    case bool(Bool)
    case int(Int)
    case string(String)
    case intArray([Int])
    case stringArray([String])
}

extension ConfigValue: Codable {
    private enum Key: String, CodingKey { case bool, int, string, ints, strings }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        if let v = try c.decodeIfPresent(Bool.self, forKey: .bool) { self = .bool(v); return }
        if let v = try c.decodeIfPresent(Int.self, forKey: .int) { self = .int(v); return }
        if let v = try c.decodeIfPresent(String.self, forKey: .string) { self = .string(v); return }
        if let v = try c.decodeIfPresent([Int].self, forKey: .ints) { self = .intArray(v); return }
        if let v = try c.decodeIfPresent([String].self, forKey: .strings) { self = .stringArray(v); return }
        throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                debugDescription: "unrecognized ConfigValue"))
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        switch self {
        case .bool(let v): try c.encode(v, forKey: .bool)
        case .int(let v): try c.encode(v, forKey: .int)
        case .string(let v): try c.encode(v, forKey: .string)
        case .intArray(let v): try c.encode(v, forKey: .ints)
        case .stringArray(let v): try c.encode(v, forKey: .strings)
        }
    }
}
