import CryptoKit
import Foundation

/// A title as rows name it (§3).
public struct WireTitle: Codable, Hashable, Sendable {
    public var type: MediaType
    public var id: Int

    public init(type: MediaType, id: Int) {
        self.type = type
        self.id = id
    }
}

/// A value with the stamp of the edit that set it. A nil value is written as `null`, never left out.
public struct WireStamped<Value: Codable & Sendable & Equatable>: Codable, Sendable, Equatable {
    public var value: Value
    public var at: WireStamp

    public init(_ value: Value, at: WireStamp) {
        self.value = value
        self.at = at
    }
}

/// A resume point: the fraction, which viewing it belongs to, and the absolute position when known.
public struct WireProgress: Codable, Sendable, Equatable {
    public var value: Double
    public var at: WireStamp
    public var viewing: Int
    public var seconds: Double?
    /// Explicit producer state. Nil is an older row whose movement must be inferred from successive positions.
    public var playing: Bool?

    public init(value: Double, at: WireStamp, viewing: Int, seconds: Double? = nil, playing: Bool? = nil) {
        self.value = value
        self.at = at
        self.viewing = viewing
        self.seconds = seconds
        self.playing = playing
    }

}

/// A title's row, `rec:<type>:<id>` (§3).
public struct TitleRow: Codable, Sendable, Equatable {
    public var schema: Int
    public var title: WireTitle
    public var status: WireStamped<WatchStatus>
    public var resume: WireProgress
    public var reaction: WireStamped<Reaction?>
    public var deleted: WireStamped<Bool>
    public var dismissed: WireStamped<Bool>
    public var episodesReset: WireStamp?
    public var addedAt: Int64
    public var watchedAt: Int64?
    /// Fields this build doesn't know, kept so writing the row back doesn't erase them.
    public var unknown: [String: JSONValue] = [:]

    private static let known: Set = ["kind", "schema", "title", "status", "resume", "reaction", "deleted",
                                     "dismissed", "episodesReset", "addedAt", "watchedAt"]

    public init(schema: Int, title: WireTitle, status: WireStamped<WatchStatus>, resume: WireProgress,
                reaction: WireStamped<Reaction?>, deleted: WireStamped<Bool>, dismissed: WireStamped<Bool>,
                episodesReset: WireStamp?, addedAt: Int64, watchedAt: Int64?, unknown: [String: JSONValue] = [:]) {
        self.schema = schema
        self.title = title
        self.status = status
        self.resume = resume
        self.reaction = reaction
        self.deleted = deleted
        self.dismissed = dismissed
        self.episodesReset = episodesReset
        self.addedAt = addedAt
        self.watchedAt = watchedAt
        self.unknown = unknown
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: AnyKey.self)
        schema = try container.decode(Int.self, forKey: AnyKey("schema"))
        title = try container.decode(WireTitle.self, forKey: AnyKey("title"))
        status = try container.decode(WireStamped<WatchStatus>.self, forKey: AnyKey("status"))
        resume = try container.decode(WireProgress.self, forKey: AnyKey("resume"))
        reaction = try container.decode(WireStamped<Reaction?>.self, forKey: AnyKey("reaction"))
        deleted = try container.decode(WireStamped<Bool>.self, forKey: AnyKey("deleted"))
        dismissed = try container.decode(WireStamped<Bool>.self, forKey: AnyKey("dismissed"))
        episodesReset = try container.decodeIfPresent(WireStamp.self, forKey: AnyKey("episodesReset"))
        addedAt = try container.decode(Int64.self, forKey: AnyKey("addedAt"))
        watchedAt = try container.decodeIfPresent(Int64.self, forKey: AnyKey("watchedAt"))
        unknown = try AnyKey.unknown(in: container, known: Self.known)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: AnyKey.self)
        try AnyKey.encode(unknown, into: &container)
        try container.encode("rec", forKey: AnyKey("kind"))
        try container.encode(schema, forKey: AnyKey("schema"))
        try container.encode(title, forKey: AnyKey("title"))
        try container.encode(status, forKey: AnyKey("status"))
        try container.encode(resume, forKey: AnyKey("resume"))
        try container.encode(reaction, forKey: AnyKey("reaction"))
        try container.encode(deleted, forKey: AnyKey("deleted"))
        try container.encode(dismissed, forKey: AnyKey("dismissed"))
        try container.encode(episodesReset, forKey: AnyKey("episodesReset"))
        try container.encode(addedAt, forKey: AnyKey("addedAt"))
        try container.encode(watchedAt, forKey: AnyKey("watchedAt"))
    }

    var newestStamp: WireStamp {
        [status.at, resume.at, reaction.at, deleted.at, dismissed.at, episodesReset ?? .zero].max() ?? .zero
    }

    /// The same result in either order and any grouping (§5).
    public static func merge(_ lhs: TitleRow, _ rhs: TitleRow) throws -> TitleRow {
        guard lhs != rhs else { return lhs }
        return try SyncCore.merge(lhs, rhs)
    }

}

/// An episode's row, `ep:<type>:<id>:<season>:<episode>` (§3).
public struct EpisodeRow: Codable, Sendable, Equatable {
    public var schema: Int
    public var title: WireTitle
    public var season: Int
    public var episode: Int
    public var progress: WireProgress
    /// Fields this build doesn't know, kept so writing the row back doesn't erase them.
    public var unknown: [String: JSONValue] = [:]

    private static let known: Set = ["kind", "schema", "title", "season", "episode", "progress"]

    public init(schema: Int, title: WireTitle, season: Int, episode: Int, progress: WireProgress,
                unknown: [String: JSONValue] = [:]) {
        self.schema = schema
        self.title = title
        self.season = season
        self.episode = episode
        self.progress = progress
        self.unknown = unknown
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: AnyKey.self)
        schema = try container.decode(Int.self, forKey: AnyKey("schema"))
        title = try container.decode(WireTitle.self, forKey: AnyKey("title"))
        season = try container.decode(Int.self, forKey: AnyKey("season"))
        episode = try container.decode(Int.self, forKey: AnyKey("episode"))
        progress = try container.decode(WireProgress.self, forKey: AnyKey("progress"))
        unknown = try AnyKey.unknown(in: container, known: Self.known)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: AnyKey.self)
        try AnyKey.encode(unknown, into: &container)
        try container.encode("ep", forKey: AnyKey("kind"))
        try container.encode(schema, forKey: AnyKey("schema"))
        try container.encode(title, forKey: AnyKey("title"))
        try container.encode(season, forKey: AnyKey("season"))
        try container.encode(episode, forKey: AnyKey("episode"))
        try container.encode(progress, forKey: AnyKey("progress"))
    }

    public static func merge(_ lhs: EpisodeRow, _ rhs: EpisodeRow) throws -> EpisodeRow {
        guard lhs != rhs else { return lhs }
        return try SyncCore.merge(lhs, rhs)
    }
}

/// A group of settings, `set:<name>` (§3): each setting its own stamped value, nil a cleared one.
public struct SettingsRow: Codable, Sendable, Equatable {
    public var schema: Int
    public var name: String
    public var values: [String: WireStamped<ConfigValue?>]
    /// Fields this build doesn't know, kept so writing the row back doesn't erase them.
    public var unknown: [String: JSONValue] = [:]

    private static let known: Set = ["kind", "schema", "name", "values"]

    public init(schema: Int, name: String, values: [String: WireStamped<ConfigValue?>],
                unknown: [String: JSONValue] = [:]) {
        self.schema = schema
        self.name = name
        self.values = values
        self.unknown = unknown
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: AnyKey.self)
        schema = try container.decode(Int.self, forKey: AnyKey("schema"))
        name = try container.decode(String.self, forKey: AnyKey("name"))
        values = try container.decode([String: WireStamped<ConfigValue?>].self, forKey: AnyKey("values"))
        unknown = try AnyKey.unknown(in: container, known: Self.known)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: AnyKey.self)
        try AnyKey.encode(unknown, into: &container)
        try container.encode("set", forKey: AnyKey("kind"))
        try container.encode(schema, forKey: AnyKey("schema"))
        try container.encode(name, forKey: AnyKey("name"))
        try container.encode(values, forKey: AnyKey("values"))
    }

    var newestStamp: WireStamp { values.values.map(\.at).max() ?? .zero }

    /// Per setting, the later stamp; a setting only one version has is kept (§5).
    public static func merge(_ lhs: SettingsRow, _ rhs: SettingsRow) throws -> SettingsRow {
        guard lhs != rhs else { return lhs }
        return try SyncCore.merge(lhs, rhs)
    }
}

/// Thirty-two episode registers (or a film's register zero), `wat:<type>:<id>:<season>:<block>`.
/// Register internals stay as JSON because den-core alone interprets and mutates them.
public struct WatchRow: Codable, Sendable, Equatable {
    public var schema: Int
    public var title: WireTitle
    public var season: Int
    public var block: Int
    public var seasonReset: WireStamp?
    public var entries: [String: JSONValue]
    public var unknown: [String: JSONValue] = [:]

    private static let known: Set = ["kind", "schema", "title", "season", "block", "seasonReset", "entries"]

    public init(schema: Int = 3, title: WireTitle, season: Int, block: Int,
                seasonReset: WireStamp? = nil, entries: [String: JSONValue],
                unknown: [String: JSONValue] = [:]) {
        self.schema = schema; self.title = title; self.season = season; self.block = block
        self.seasonReset = seasonReset; self.entries = entries; self.unknown = unknown
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: AnyKey.self)
        schema = try container.decode(Int.self, forKey: AnyKey("schema"))
        title = try container.decode(WireTitle.self, forKey: AnyKey("title"))
        season = try container.decode(Int.self, forKey: AnyKey("season"))
        block = try container.decode(Int.self, forKey: AnyKey("block"))
        seasonReset = try container.decodeIfPresent(WireStamp.self, forKey: AnyKey("seasonReset"))
        entries = try container.decode([String: JSONValue].self, forKey: AnyKey("entries"))
        unknown = try AnyKey.unknown(in: container, known: Self.known)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: AnyKey.self)
        try AnyKey.encode(unknown, into: &container)
        try container.encode("wat", forKey: AnyKey("kind"))
        try container.encode(schema, forKey: AnyKey("schema"))
        try container.encode(title, forKey: AnyKey("title"))
        try container.encode(season, forKey: AnyKey("season"))
        try container.encode(block, forKey: AnyKey("block"))
        try container.encode(seasonReset, forKey: AnyKey("seasonReset"))
        try container.encode(entries, forKey: AnyKey("entries"))
    }
}

/// Provider settlements, `snt:<provider>:<account>:<target>`.
public struct ReceiptRow: Codable, Sendable, Equatable {
    public var schema: Int
    public var provider: String
    public var account: String
    public var target: String
    public var entries: [String: JSONValue]
    public var unknown: [String: JSONValue] = [:]

    private static let known: Set = ["kind", "schema", "provider", "account", "target", "entries"]

    public init(schema: Int = 3, provider: String, account: String, target: String,
                entries: [String: JSONValue], unknown: [String: JSONValue] = [:]) {
        self.schema = schema; self.provider = provider; self.account = account
        self.target = target; self.entries = entries; self.unknown = unknown
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: AnyKey.self)
        schema = try container.decode(Int.self, forKey: AnyKey("schema"))
        provider = try container.decode(String.self, forKey: AnyKey("provider"))
        account = try container.decode(String.self, forKey: AnyKey("account"))
        target = try container.decode(String.self, forKey: AnyKey("target"))
        entries = try container.decode([String: JSONValue].self, forKey: AnyKey("entries"))
        unknown = try AnyKey.unknown(in: container, known: Self.known)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: AnyKey.self)
        try AnyKey.encode(unknown, into: &container)
        try container.encode("snt", forKey: AnyKey("kind"))
        try container.encode(schema, forKey: AnyKey("schema"))
        try container.encode(provider, forKey: AnyKey("provider"))
        try container.encode(account, forKey: AnyKey("account"))
        try container.encode(target, forKey: AnyKey("target"))
        try container.encode(entries, forKey: AnyKey("entries"))
    }
}

/// One row of the library, of any kind.
public enum WireRow: Codable, Sendable, Equatable {
    case title(TitleRow)
    case episode(EpisodeRow)
    case settings(SettingsRow)
    case watch(WatchRow)
    case receipt(ReceiptRow)
    /// A library v4 document (wire/library-v4.md §3). Its `format` stands in for a schema.
    case document(LibraryDocument)

    public var schema: Int {
        switch self {
        case .title(let row): row.schema
        case .episode(let row): row.schema
        case .settings(let row): row.schema
        case .watch(let row): row.schema
        case .receipt(let row): row.schema
        case .document(let document): document.format
        }
    }

    /// A v2 or v3 row a v4 library must not hold: reading one means the library was restored, or an old build wrote
    /// it, and the switch runs again (§10).
    public var isLegacy: Bool {
        switch self {
        case .title, .episode, .watch, .receipt: true
        case .settings(let row): row.name.hasPrefix("tracker-event:")
        case .document: false
        }
    }

    /// Two versions of one row merged (§5); nil for rows of different kinds, which can't share a key.
    ///
    /// Identical versions skip the boundary. Merge is idempotent, so a row merged with its own equal is that
    /// row — and the reconciler rebuilds every row it can speak for twice a minute, almost all of them against
    /// an unchanged copy of themselves. Each of those was a JSON encode, an FFI hop and a decode: 20,470 merge
    /// calls and 15 MB a minute on an idle device, to re-derive state that had not moved.
    public static func merge(_ lhs: WireRow, _ rhs: WireRow) throws -> WireRow? {
        guard lhs.name == rhs.name else { return nil }
        guard lhs != rhs else { return lhs }
        if case .document(let left) = lhs, case .document(let right) = rhs {
            guard case .object(let merged) = try SyncCore.docMerge(left.json, right.json) else { return nil }
            return .document(try LibraryDocument(body: merged))
        }
        return try SyncCore.merge(lhs, rhs)
    }

    /// The name the row's key is the HMAC of.
    public var name: String {
        switch self {
        case .title(let row): return "rec:\(row.title.type.rawValue):\(row.title.id)"
        case .episode(let row): return "ep:\(row.title.type.rawValue):\(row.title.id):\(row.season):\(row.episode)"
        case .settings(let row): return "set:\(row.name)"
        case .watch(let row): return "wat:\(row.title.type.rawValue):\(row.title.id):\(row.season):\(row.block)"
        case .receipt(let row):
            if row.target.hasPrefix("rec:") {
                let digest = Array(SHA256.hash(data: Data(row.target.utf8)))
                return String(format: "snt:%@:%@:t%02x%01x", row.provider, row.account,
                              digest[0], digest[1] >> 4)
            }
            return "snt:\(row.provider):\(row.account):\(row.target)"
        case .document(let document): return document.name
        }
    }

    public init(from decoder: any Decoder) throws {
        let kind = try decoder.container(keyedBy: AnyKey.self).decode(String.self, forKey: AnyKey("kind"))
        switch kind {
        case "rec": self = .title(try TitleRow(from: decoder))
        case "ep": self = .episode(try EpisodeRow(from: decoder))
        case "set": self = .settings(try SettingsRow(from: decoder))
        case "wat": self = .watch(try WatchRow(from: decoder))
        case "snt": self = .receipt(try ReceiptRow(from: decoder))
        case "title", "season", "delivery": self = .document(try LibraryDocument(from: decoder))
        default: throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "unknown row kind \(kind)"))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .title(let row): try row.encode(to: encoder)
        case .episode(let row): try row.encode(to: encoder)
        case .settings(let row): try row.encode(to: encoder)
        case .watch(let row): try row.encode(to: encoder)
        case .receipt(let row): try row.encode(to: encoder)
        case .document(let document): try document.encode(to: encoder)
        }
    }
}

/// A coding key for any field name, so rows can keep the fields they don't know.
struct AnyKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(_ name: String) { stringValue = name }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }

    static func unknown(in container: KeyedDecodingContainer<AnyKey>, known: Set<String>) throws -> [String: JSONValue] {
        var fields: [String: JSONValue] = [:]
        for key in container.allKeys where !known.contains(key.stringValue) {
            fields[key.stringValue] = try container.decode(JSONValue.self, forKey: key)
        }
        return fields
    }

    static func encode(_ fields: [String: JSONValue], into container: inout KeyedEncodingContainer<AnyKey>) throws {
        for (name, value) in fields { try container.encode(value, forKey: AnyKey(name)) }
    }

    /// Unknown fields come from the version whose newest stamp is later, then the other (§5).
    static func mergeUnknown(_ lhs: [String: JSONValue], _ lhsNewest: WireStamp,
                             _ rhs: [String: JSONValue], _ rhsNewest: WireStamp) -> [String: JSONValue] {
        rhsNewest > lhsNewest ? lhs.merging(rhs) { _, newer in newer } : rhs.merging(lhs) { _, newer in newer }
    }
}
