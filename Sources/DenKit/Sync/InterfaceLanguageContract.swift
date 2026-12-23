import Foundation

/// Den's closed, profile-scoped presentation language set.
public enum InterfaceLanguage: String, CaseIterable, Codable, Sendable {
    case english = "en"
    case spanish = "es"
    case swedish = "sv"

    public var localeIdentifier: String {
        switch self {
        case .english: "en-US"
        case .spanish: "es-ES"
        case .swedish: "sv-SE"
        }
    }

    /// English intentionally keeps the established no-language TMDB cache namespace.
    public var tmdbLanguage: String? { self == .english ? nil : localeIdentifier }

    public var selfName: String {
        switch self {
        case .english: "English"
        case .spanish: "Español"
        case .swedish: "Svenska"
        }
    }
}

/// Pure adapter to den-core's presence-sensitive interface-language operation.
public enum InterfaceLanguageContract {
    public static let key = "den.interfaceLanguage"

    public struct Selection: Sendable, Equatable {
        public let language: InterfaceLanguage
        public let explicit: Bool
        public let supported: Bool
        public let storedLanguage: String?

        public init(language: InterfaceLanguage, explicit: Bool, supported: Bool, storedLanguage: String?) {
            self.language = language
            self.explicit = explicit
            self.supported = supported
            self.storedLanguage = storedLanguage
        }
    }

    private struct ReadAnswer: Decodable {
        struct WireSelection: Decodable {
            let language: String
            let explicit: Bool
            let supported: Bool
            let storedLanguage: String?
        }
        let version: Int
        let selection: WireSelection
    }

    private struct WriteAnswer: Decodable {
        let version: Int
        let changes: [String: ConfigValue?]
    }

    public static func read(_ values: [String: ConfigValue?]) throws -> Selection {
        var input: [String: JSONValue] = [:]
        if values.keys.contains(key), case .some(let value) = values[key] {
            input[key] = try value.map(SyncCore.value) ?? .null
        }
        let answer: ReadAnswer = try SyncCore.call([
            "op": .string("preferences_interface_language_v1"),
            "operation": .string("read"),
            "values": .object(input),
        ])
        guard answer.version == 1, let language = InterfaceLanguage(rawValue: answer.selection.language) else {
            throw ContractError.protocolMismatch
        }
        return Selection(language: language, explicit: answer.selection.explicit,
                         supported: answer.selection.supported,
                         storedLanguage: answer.selection.storedLanguage)
    }

    public static func changes(for language: InterfaceLanguage) throws -> [String: ConfigValue?] {
        let answer: WriteAnswer = try SyncCore.call([
            "op": .string("preferences_interface_language_v1"),
            "operation": .string("write"),
            "language": .string(language.rawValue),
        ])
        guard answer.version == 1, Set(answer.changes.keys) == [key] else {
            throw ContractError.protocolMismatch
        }
        return answer.changes
    }

    private enum ContractError: Swift.Error { case protocolMismatch }
}
