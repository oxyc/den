import Foundation

/// Which of a library's two queues at den-edge a request is drained from (den-spec wire/assistant-v1.md §16): every
/// device drains the library queue; only a TV drains the TV queue, for the ops that play.
public enum AssistantQueue: String, Sendable {
    case library, tv
}

/// What an assistant asked for, as den-core accepted it (den-spec wire/assistant-v1.md §4): one of the four ops a
/// person's own tap on a title makes, or one of the two that play on the TV (§16).
public enum AssistantAction: Equatable, Sendable {
    case watchlistAdd(WireTitle)
    case watchlistRemove(WireTitle)
    /// Seen or unseen on a film, a series, one season of it, or one episode.
    case seen(WireTitle, value: Bool, season: Int?, episode: Int?)
    /// The reaction; nil clears it.
    case rate(WireTitle, Reaction?)
    /// Play a film or an episode; a series with no episode plays where it stands.
    case play(WireTitle, season: Int?, episode: Int?)
    case playTrailer(WireTitle)

    /// The op's name on the wire, which is also how the log line names it.
    public var op: String {
        switch self {
        case .watchlistAdd: "watchlist_add"
        case .watchlistRemove: "watchlist_remove"
        case .seen: "seen"
        case .rate: "rate"
        case .play: "play"
        case .playTrailer: "play_trailer"
        }
    }

    public var title: WireTitle {
        switch self {
        case .watchlistAdd(let title), .watchlistRemove(let title), .seen(let title, _, _, _), .rate(let title, _),
             .play(let title, _, _), .playTrailer(let title): title
        }
    }

    /// The queue the action belongs in: the TV's for the ops that play, the library's for the rest.
    public var queue: AssistantQueue {
        switch self {
        case .play, .playTrailer: .tv
        default: .library
        }
    }

    /// The op and arguments den-core accepted. Nil for anything this build does not know how to perform, which
    /// den-core's own validation makes unreachable for a v1 request.
    public init?(op: String, args: JSONValue) {
        guard case .object(let args) = args,
              let title = Self.title(args["title"]) else { return nil }
        if let action = Self.libraryAction(op, title, args) ?? Self.playAction(op, title, args) {
            self = action
        } else {
            return nil
        }
    }

    private static func playAction(_ op: String, _ title: WireTitle, _ args: [String: JSONValue]) -> AssistantAction? {
        switch op {
        case "play": .play(title, season: integer(args["season"]), episode: integer(args["episode"]))
        case "play_trailer": .playTrailer(title)
        default: nil
        }
    }

    private static func libraryAction(_ op: String, _ title: WireTitle, _ args: [String: JSONValue]) -> AssistantAction? {
        switch op {
        case "watchlist_add":
            return .watchlistAdd(title)
        case "watchlist_remove":
            return .watchlistRemove(title)
        case "seen":
            guard case .bool(let value)? = args["value"] else { return nil }
            return .seen(title, value: value, season: integer(args["season"]), episode: integer(args["episode"]))
        case "rate":
            switch rating(args["value"]) {
            case .cleared?: return .rate(title, nil)
            case .reaction(let reaction)?: return .rate(title, reaction)
            case nil: return nil
            }
        default:
            return nil
        }
    }

    private enum Rating { case cleared, reaction(Reaction) }

    /// A rating's value: a reaction, or null to clear it. Nil for anything else.
    private static func rating(_ value: JSONValue?) -> Rating? {
        switch value {
        case .null?: return .cleared
        case .string(let name)?:
            guard let reaction = Reaction(rawValue: name), reaction != .seen else { return nil }
            return .reaction(reaction)
        default: return nil
        }
    }

    private static func title(_ value: JSONValue?) -> WireTitle? {
        guard case .object(let fields)? = value, case .string(let type)? = fields["type"],
              let mediaType = MediaType(rawValue: type), mediaType != .person,
              let id = integer(fields["id"]) else { return nil }
        return WireTitle(type: mediaType, id: id)
    }

    private static func integer(_ value: JSONValue?) -> Int? {
        guard case .number(let number)? = value, number == number.rounded(), abs(number) <= 9_007_199_254_740_991
        else { return nil }
        return Int(number)
    }
}

/// One grant as `assistant_grants` lists it for Settings (§5). A grant that is not well formed has only its id and state.
public struct AssistantGrant: Decodable, Sendable, Equatable, Identifiable {
    public enum State: String, Decodable, Sendable { case active, expired, revoked, newer, malformed }

    public let grant: String
    public let client: String?
    public let ops: [String]?
    public let cap: Int?
    public let createdAt: Int64?
    public let expiresAt: Int64?
    public let revokedAt: Int64?
    public let state: State

    public var id: String { grant }

    public init(grant: String, client: String? = nil, ops: [String]? = nil, cap: Int? = nil, createdAt: Int64? = nil,
                expiresAt: Int64? = nil, revokedAt: Int64? = nil, state: State) {
        self.grant = grant; self.client = client; self.ops = ops; self.cap = cap
        self.createdAt = createdAt; self.expiresAt = expiresAt; self.revokedAt = revokedAt; self.state = state
    }
}

/// One read record as `assistant_grants` lists it (§15): a connection allowed to read the watchlist and history.
public struct AssistantRead: Decodable, Sendable, Equatable, Identifiable {
    public let grant: String
    public let client: String?
    public let createdAt: Int64?
    public let expiresAt: Int64?
    public let revokedAt: Int64?
    public let state: AssistantGrant.State

    public var id: String { grant }

    public init(grant: String, client: String? = nil, createdAt: Int64? = nil, expiresAt: Int64? = nil,
                revokedAt: Int64? = nil, state: AssistantGrant.State) {
        self.grant = grant; self.client = client; self.createdAt = createdAt
        self.expiresAt = expiresAt; self.revokedAt = revokedAt; self.state = state
    }
}

/// Every connection the library lists: those that may change it, and those that may read it (a connection may be both).
public struct AssistantConnections: Decodable, Sendable, Equatable {
    public var grants: [AssistantGrant]
    public var reads: [AssistantRead]
    /// The play records (§16), in the same shape: a connection may play on the TV while one is live.
    public var plays: [AssistantRead]

    public init(grants: [AssistantGrant] = [], reads: [AssistantRead] = [], plays: [AssistantRead] = []) {
        self.grants = grants
        self.reads = reads
        self.plays = plays
    }

    private enum Key: String, CodingKey { case grants, reads, plays }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        grants = try container.decodeIfPresent([AssistantGrant].self, forKey: .grants) ?? []
        reads = try container.decodeIfPresent([AssistantRead].self, forKey: .reads) ?? []
        plays = try container.decodeIfPresent([AssistantRead].self, forKey: .plays) ?? []
    }
}

/// den-core's answer to `assistant_projection` (§15).
struct AssistantProjectionPlan: Decodable {
    struct Publish: Decodable {
        let grant: String
        let set: String
        let parts: [String]
    }

    struct Counts: Decodable { let watchlist: Int; let `continue`: Int; let seen: Int; let rated: Int? }

    let publish: [Publish]
    let delete: [String]
    let digest: String
    let counts: Counts
    let skipped: Int
}

/// den-core's answer to `assistant_open`: the request accepted, with the entry to record in `set:assistant-applied`,
/// or the first rule it failed.
struct AssistantOpened: Decodable {
    struct Accept: Decodable {
        let grant: String
        let id: String
        let at: Int64
        let op: String
        let args: JSONValue
        /// The stamp the request's effect is written at: its own `at`, this device's id (§6 *Performing*).
        let stamp: WireStamp
        /// The applied entry: its name in `set:assistant-applied` and its tagged value.
        let setting: String
        let value: ConfigValue
    }

    enum Outcome { case accept(Accept), reject(String) }
    let outcome: Outcome

    private enum Key: String, CodingKey { case accept, reject }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        if let accept = try container.decodeIfPresent(Accept.self, forKey: .accept) {
            outcome = .accept(accept)
        } else {
            outcome = .reject(try container.decode(String.self, forKey: .reject))
        }
    }
}
