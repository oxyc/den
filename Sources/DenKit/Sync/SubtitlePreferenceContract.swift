import Foundation

/// The profile-scoped subtitle choice shared by Apple and Web (den-spec preferences-v1).
public enum SubtitlePreferenceChoice: Sendable, Equatable {
    case automatic
    case off
    case language(String)
}

/// Pure adapter to den-core's atomic two-key subtitle preference operation.
public enum SubtitlePreferenceContract {
    public static let preferredLanguageKey = "den.preferredSubtitleLanguage"
    public static let explicitPreferenceKey = "den.hasExplicitSubtitlePreference"
    public static let keys = [preferredLanguageKey, explicitPreferenceKey]

    private struct ReadAnswer: Decodable {
        struct Choice: Decodable {
            let mode: String
            let language: String?
        }
        let version: Int
        let choice: Choice
    }

    private struct WriteAnswer: Decodable {
        let version: Int
        let changes: [String: ConfigValue?]
    }

    /// Key presence matters: a lone preferred-language tombstone is the explicit Off written by stale Web builds.
    public static func read(_ values: [String: ConfigValue?]) throws -> SubtitlePreferenceChoice {
        var input: [String: JSONValue] = [:]
        for key in keys where values.keys.contains(key) {
            guard case .some(let value) = values[key] else { continue }
            input[key] = try value.map(SyncCore.value) ?? .null
        }
        let answer: ReadAnswer = try SyncCore.call([
            "op": .string("preferences_subtitle_v1"),
            "operation": .string("read"),
            "values": .object(input),
        ])
        guard answer.version == 1 else { throw ContractError.protocolMismatch }
        switch (answer.choice.mode, answer.choice.language) {
        case ("automatic", nil): return .automatic
        case ("off", nil): return .off
        case ("language", .some(let language)): return .language(language)
        default: throw ContractError.protocolMismatch
        }
    }

    /// Both returned members must be committed to one `set:prefs` edit and rolled back together.
    public static func changes(for choice: SubtitlePreferenceChoice) throws -> [String: ConfigValue?] {
        let encoded: JSONValue
        switch choice {
        case .automatic:
            encoded = .object(["mode": .string("automatic")])
        case .off:
            encoded = .object(["mode": .string("off")])
        case .language(let language):
            encoded = .object(["mode": .string("language"), "language": .string(language)])
        }
        let answer: WriteAnswer = try SyncCore.call([
            "op": .string("preferences_subtitle_v1"),
            "operation": .string("write"),
            "choice": encoded,
        ])
        guard answer.version == 1, Set(answer.changes.keys) == Set(keys) else {
            throw ContractError.protocolMismatch
        }
        return answer.changes
    }

    private enum ContractError: Swift.Error { case protocolMismatch }
}
