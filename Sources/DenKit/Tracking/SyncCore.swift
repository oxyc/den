import DenCore
import Foundation

/// Transport adapter for the shared Rust policy. Errors must pause reconciliation, never stand for
/// an empty command set or a successful provider receipt. No native fallback policy is maintained.
enum SyncCore {
    enum Failure: Error { case protocolMismatch, rejected(String) }

    static func value<T: Encodable>(_ input: T) throws -> JSONValue {
        try JSONValue.parse(JSONEncoder().encode(input))
    }

    static func merge<T: Codable>(_ lhs: T, _ rhs: T) throws -> T {
        try call(["op": .string("merge"), "a": value(lhs), "b": value(rhs)])
    }

    enum ProfilesSnapshotDigestKind: String, Sendable { case source, owner }

    /// RFC 8785 canonical source/profile snapshot evidence shared by born households and key reset.
    static func profilesSnapshotDigest(_ kind: ProfilesSnapshotDigestKind, input: JSONValue) throws -> String {
        try call(["op": .string("profiles_snapshot_digest"), "kind": .string(kind.rawValue), "input": input])
    }

    static func profilesValidate(_ document: JSONValue, stored: Bool = true) throws -> JSONValue {
        try call(["op": .string("profiles_validate"), "document": document, "stored": .bool(stored)])
    }

    /// Converge two authenticated profile directories. Conflict handling must use this operation rather than a
    /// client-side field merge so tombstones, key versions and future extensions keep the shared contract order.
    static func profilesMerge(_ lhs: JSONValue, _ rhs: JSONValue) throws -> JSONValue {
        try call(["op": .string("profiles_merge"), "a": lhs, "b": rhs])
    }

    /// Apply the complete Kid entry produced by `profiles_create_next` to one freshly read directory.
    static func profilesCreate(_ document: JSONValue, profile: String, entry: JSONValue) throws -> JSONValue {
        try call([
            "op": .string("profiles_apply"), "document": document, "operation": .string("create"),
            "profile": .string(profile), "entry": entry,
        ])
    }

    /// Rotate one live profile's library register through den-core's canonical stamped operation. A compound reset
    /// applies this once per verified candidate using one durable fresh stamp; Swift never patches the register.
    static func profilesRotateLibrary(_ document: JSONValue, profile: String, keyVersion: Int,
                                      key: String, at: WireStamp) throws -> JSONValue {
        try call([
            "op": .string("profiles_apply"), "document": document, "operation": .string("library"),
            "profile": .string(profile),
            "value": .object(["keyVersion": .number(Double(keyVersion)), "key": .string(key)]),
            "at": try value(at),
        ])
    }

    struct ProfileDirectoryMaterialization: Decodable, Equatable {
        let directory: JSONValue
        let jcs: String
        let plaintext: String
    }

    /// Return den-core's validated logical directory and exact seal-ready compressed bytes.
    static func profilesMaterialize(_ document: JSONValue) throws -> ProfileDirectoryMaterialization {
        try call(["op": .string("profiles_materialize"), "document": document])
    }

    /// Choose one crash-safe persistent-Kid creation effect. Swift executes effects but owns no lifecycle policy.
    static func profilesCreateNext(_ input: JSONValue) throws -> JSONValue {
        try call(["op": .string("profiles_create_next"), "input": input])
    }

    enum ProfileResetDecision: Decodable, Equatable {
        enum Effect: String, Decodable {
            case moveLiveProfiles = "move-live-profiles"
            case commitSuccessorHousehold = "commit-successor-household"
            case retireOldLibraries = "retire-old-libraries"
            case complete
        }

        case moveLiveProfiles(profiles: [String])
        case commitSuccessorHousehold
        case retireOldLibraries(profiles: [String], household: Bool)
        case complete

        private struct Field: CodingKey {
            let stringValue: String
            let intValue: Int? = nil
            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Field.self)
            let effectKey = Field(stringValue: "effect")!
            let profilesKey = Field(stringValue: "profiles")!
            let householdKey = Field(stringValue: "household")!
            let effect = try container.decode(Effect.self, forKey: effectKey)
            let actual = Set(container.allKeys.map(\.stringValue))
            switch effect {
            case .moveLiveProfiles:
                guard actual == ["effect", "profiles"] else { throw Self.malformed(decoder) }
                let profiles = try container.decode([String].self, forKey: profilesKey)
                guard !profiles.isEmpty, Self.validProfiles(profiles) else { throw Self.malformed(decoder) }
                self = .moveLiveProfiles(profiles: profiles)
            case .commitSuccessorHousehold:
                guard actual == ["effect"] else { throw Self.malformed(decoder) }
                self = .commitSuccessorHousehold
            case .retireOldLibraries:
                self = try Self.retirement(from: container, actual: actual, profilesKey: profilesKey,
                                           householdKey: householdKey, decoder: decoder)
            case .complete:
                guard actual == ["effect"] else { throw Self.malformed(decoder) }
                self = .complete
            }
        }

        private static func validProfiles(_ profiles: [String]) -> Bool {
            profiles == profiles.sorted() && Set(profiles).count == profiles.count && profiles.allSatisfy { id in
                id.count == 32 && id.utf8.allSatisfy { byte in
                    (48...57).contains(byte) || (97...102).contains(byte)
                }
            }
        }

        private static func hasRetirementTarget(_ profiles: [String], household: Bool) -> Bool {
            household || !profiles.isEmpty
        }

        private static func retirement(from container: KeyedDecodingContainer<Field>, actual: Set<String>,
                                       profilesKey: Field, householdKey: Field,
                                       decoder: any Decoder) throws -> Self {
            guard actual == ["effect", "profiles", "household"] else { throw malformed(decoder) }
            let profiles = try container.decode([String].self, forKey: profilesKey)
            guard validProfiles(profiles) else { throw malformed(decoder) }
            let household = try container.decode(Bool.self, forKey: householdKey)
            guard hasRetirementTarget(profiles, household: household) else { throw malformed(decoder) }
            return .retireOldLibraries(profiles: profiles, household: household)
        }

        private static func malformed(_ decoder: any Decoder) -> DecodingError {
            .dataCorrupted(.init(codingPath: decoder.codingPath,
                                 debugDescription: "malformed profile reset decision"))
        }
    }

    /// Choose the next effect in one compound household/profile key reset. The caller owns random-key generation,
    /// durable evidence and every move/retirement effect; Swift must not infer that a partial reset is complete.
    static func profilesResetNext(_ input: JSONValue) throws -> ProfileResetDecision {
        do {
            return try call(["op": .string("profiles_reset_next"), "input": input])
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.protocolMismatch
        }
    }

    struct ProfilePreferencePartition: Decodable, Equatable {
        let household: [String: JSONValue]
        let owner: [String: JSONValue]
        let ownerMaturity: JSONValue
    }

    struct LegacyProfilePolicy: Decodable, Equatable {
        let maximumAge: Int?
        let unknownRatings: String
    }

    /// The profiles-v1 migration partition. Unknown and future settings deliberately remain household-owned;
    /// only den-core's explicit personal-key set can move into Owner.
    static func profilesPartitionPreferences(_ values: [String: JSONValue]) throws -> ProfilePreferencePartition {
        try call(["op": .string("profiles_partition_preferences"), "values": .object(values)])
    }

    /// Convert the old household maturity ceiling into the profiles-v1 policy shape. A missing ceiling is still
    /// a policy (`maximumAge: null`, fail-open), not an absent policy.
    static func profilePolicyNormalizeLegacy(_ legacy: String?) throws -> LegacyProfilePolicy {
        try call(["op": .string("profile_policy_normalize_legacy"),
                  "legacy": legacy.map(JSONValue.string) ?? .null])
    }

    struct EpisodeProjection: Decodable, Equatable {
        let watched: Bool
        let resume: WireProgress?
        let viewing: Int
        let watchedAt: Int64?

        enum CodingKeys: String, CodingKey { case watched, resume, viewing; case watchedAt = "watched_at" }
    }

    static func decide(command: JSONValue, remote: JSONValue) throws -> JSONValue {
        try call(["op": .string("decide"), "command": command, "remote": remote])
    }

    /// When to try again after `attempts` failures: the policy's capped exponential delay, and never before
    /// `retryAfter` — the moment the provider named.
    static func retry(attempts: Int, now: Date, retryAfter: Date? = nil) throws -> Date {
        var request: [String: JSONValue] = ["op": .string("retry"), "attempts": .number(Double(attempts)),
            "now": .number((now.timeIntervalSince1970 * 1000).rounded(.down))]
        if let retryAfter {
            request["retry_after"] = .number(Swift.max(0, (retryAfter.timeIntervalSince1970 * 1000).rounded(.up)))
        }
        let milliseconds: Int64 = try call(request)
        return Date(timeIntervalSince1970: Double(milliseconds) / 1000)
    }

    /// An assistant's request opened and checked against the library's rows (den-spec assistant-v1 §6): accepted with
    /// the applied entry to record, or rejected with the first rule it failed. A rejection is an answer; only a
    /// request the policy cannot read throws.
    /// `device` is this device's stamp id; `localRevoked` and `localApplied` are the device's own records, which the
    /// policy unions with the rows (§6), so a row a den-edge served stale cannot undo what this device has seen.
    /// For the TV's queue (§16) `queue` is `.tv`, `rows.play` the play records, and `awakeSince` when the TV last woke
    /// or came to the foreground: a play older than that is stale, however recent.
    static func assistantOpen(library: String, device: String, sealed: String, rows: AssistantRowSet,
                              queue: AssistantQueue = .library, awakeSince: Date? = nil,
                              now: Date) throws -> AssistantOpened {
        var request: [String: JSONValue] = [
            "op": .string("assistant_open"), "library": .string(library), "device": .string(device),
            "sealed": .string(sealed), "assistant": try value(rows.assistant), "grants": try value(rows.grants),
            "applied": try value(rows.applied), "play": try value(rows.play),
            "localRevoked": try value(rows.localRevoked.sorted()), "localApplied": try value(rows.localApplied),
            "now": unixMilliseconds(now),
        ]
        if queue == .tv {
            request["queue"] = .string(queue.rawValue)
            request["awakeSince"] = unixMilliseconds(awakeSince ?? now)
        }
        return try call(request)
    }

    struct PlaybackReceiptOpened: Decodable, Equatable {
        struct Accepted: Decodable, Equatable {
            struct Write: Decodable, Equatable {
                let value: Double
                let seconds: Double
            }

            let id: String
            let title: WireTitle
            let season: Int?
            let episode: Int?
            let endedAt: Int64
            let write: Write
            let setting: String
            let value: ConfigValue
        }

        let accept: Accepted?
        let reject: String?
    }

    static func playbackReceiptOpen(library: String, device: String, sealed: String,
                                    rows: PlaybackReceiptRowSet, now: Date) throws -> PlaybackReceiptOpened {
        try call([
            "op": .string("playback_receipt_open"), "library": .string(library),
            "device": .string(device), "sealed": .string(sealed),
            "assistant": try value(rows.assistant), "applied": try value(rows.applied),
            "localApplied": try value(rows.localApplied), "now": unixMilliseconds(now),
        ])
    }

    struct AssistantDropboxKey: Decodable, Equatable {
        let kid: String
        let publicKey: String
        enum CodingKeys: String, CodingKey { case kid; case publicKey = "public" }
    }

    static func assistantDropbox(_ row: SettingsRow?) throws -> AssistantDropboxKey? {
        try call(["op": .string("assistant_dropbox"), "assistant": try value(row)])
    }

    /// The applied entries `assistant_prune` names, in the row or the device's record (§5).
    static func assistantPrune(applied: SettingsRow?, localApplied: [String: ConfigValue], now: Date) throws -> [String] {
        struct Pruned: Decodable { let remove: [String] }
        let pruned: Pruned = try call(["op": .string("assistant_prune"), "applied": try value(applied),
                                       "localApplied": try value(localApplied), "now": unixMilliseconds(now)])
        return pruned.remove
    }

    /// The grants row and the read records as Settings lists them, each with its state (§5, §15).
    static func assistantGrants(_ grants: SettingsRow?, read: SettingsRow? = nil, play: SettingsRow? = nil,
                                localRevoked: Set<String>, now: Date) throws -> AssistantConnections {
        try call(["op": .string("assistant_grants"), "grants": try value(grants), "read": try value(read),
                  "play": try value(play), "localRevoked": try value(localRevoked.sorted()),
                  "now": unixMilliseconds(now)])
    }

    /// What the library's lists look like to each read connection, sealed (§15): the parts to publish, the grants
    /// whose projection den-edge should drop, and the digest of the lists. A library too large to seal whole throws
    /// `Failure.rejected("too_large")`.
    static func assistantProjection(library: String, documents: [JSONValue], // swiftlint:disable:this function_parameter_count
                                    layouts: [String: JSONValue], head: Int, read: SettingsRow?,
                                    grants: SettingsRow?, prefs: SettingsRow?, localRevoked: Set<String>,
                                    random: String, now: Date) throws -> AssistantProjectionPlan {
        try call(["op": .string("assistant_projection"), "library": .string(library), "documents": .array(documents),
                  "layouts": .object(layouts), "head": .number(Double(head)), "read": try value(read),
                  "grants": try value(grants), "prefs": try value(prefs),
                  "localRevoked": try value(localRevoked.sorted()), "random": .string(random),
                  "now": unixMilliseconds(now)])
    }

    /// `value` (a grant's tagged setting value) with `revokedAt` set, or kept when earlier.
    static func assistantRevoke(grant: String, value tagged: ConfigValue, now: Date) throws -> ConfigValue {
        struct Revoked: Decodable { let value: ConfigValue }
        let revoked: Revoked = try call(["op": .string("assistant_revoke"), "grant": .string(grant),
                                         "value": try value(tagged), "now": unixMilliseconds(now)])
        return revoked.value
    }

    private static func unixMilliseconds(_ date: Date) -> JSONValue {
        .number((date.timeIntervalSince1970 * 1000).rounded(.down))
    }

    static func call<T: Decodable>(_ request: [String: JSONValue], as: T.Type = T.self) throws -> T {
        #if DEBUG
        try SyncCoreTesting.refusal?(request)
        #endif
        let op: String
        if case .string(let name)? = request["op"] { op = name } else { op = "unnamed" }
        let started = SyncCoreTally.current == nil ? nil : ContinuousClock.now
        let payload = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        if let started { SyncCoreTally.current?.noteEncode(ContinuousClock.now - started) }
        return try evaluate(payload, op: op)
    }

    /// `call`, for a request already written as JSON text.
    static func evaluate<T: Decodable>(_ payload: String, op: String, as: T.Type = T.self) throws -> T {
        let tally = SyncCoreTally.current
        let started = tally == nil ? nil : ContinuousClock.now
        let result = DenCore.evaluate(request: payload)
        // How much work this boundary is actually being asked to do. Every row merge, every tracker event and
        // every retry comes through here, so the rate isn't apparent from any one call site — and a footprint
        // that climbs with wall-clock can only be blamed on, or cleared of, a rate that is measured.
        meter.note(op: op, bytes: payload.utf8.count + result.utf8.count)
        guard let tally, let started else { return try decodeReply(result) }
        let evaluated = ContinuousClock.now
        defer {
            tally.note(op, bytes: payload.utf8.count + result.utf8.count, evaluate: evaluated - started,
                       decode: ContinuousClock.now - evaluated)
        }
        return try decodeReply(result)
    }

    /// One call to a den-core object rather than `evaluate` (`HeldDocuments`), counted as `evaluate` counts its calls:
    /// `bytes` each way, the whole call as its evaluate time.
    static func metered<T>(_ op: String, sent: Int, _ body: () throws -> T, received: (T) -> Int) rethrows -> T {
        let tally = SyncCoreTally.current
        let started = ContinuousClock.now
        let result = try body()
        let bytes = sent + received(result)
        meter.note(op: op, bytes: bytes)
        tally?.note(op, bytes: bytes, evaluate: ContinuousClock.now - started)
        return result
    }

    struct Command: Decodable {
        let kind: PendingPush.Kind
        let title: WireTitle
        let season: Int?
        let episode: Int?
        let added: Bool
        let rating: Int?
        let at: Int64
        let stamp: WireStamp
        let eventID: String

        func pending(now: Date) -> PendingPush {
            var push = PendingPush(kind: kind, id: MediaIdentifier(title.id, title.type),
                                   season: season, episode: episode, added: added, rating: rating,
                                   at: Date(timeIntervalSince1970: Double(at) / 1000), enqueuedAt: now)
            push.stamp = stamp
            push.eventID = eventID
            return push
        }
    }

    struct Decision: Decodable {
        enum Action: String, Decodable { case send, acknowledge, superseded, hold }
        let action: Action
        let reason: String
    }

    static func decision(_ push: PendingPush, snapshot: TrackerJournalSnapshot, simkl: Bool) throws -> Decision {
        let item = TrackedItem(id: push.id, season: push.season, episode: push.episode)
        let mark = snapshot.watched.first { $0.item == item }
        let listed = snapshot.watchlist.first { $0.id == push.id }
        let rated = snapshot.ratings.first { $0.id == push.id }
        func milliseconds(_ date: Date, remote: Bool = true) -> JSONValue {
            // Never round a newer remote edit down onto an older local command.
            let value = (date.timeIntervalSince1970 * 1000).rounded(remote ? .up : .down)
            return value.isFinite && value > 0 && value <= 9_007_199_254_740_991 ? .number(value) : .null
        }
        let remote: [String: JSONValue] = [
            "authoritative": .bool(true), "account_matches": .bool(true), "simkl": .bool(simkl),
            "watched": mark.map { .object(["at": milliseconds($0.watchedAt)]) } ?? .null,
            "listed": listed.map { .object(["at": milliseconds($0.addedAt)]) } ?? .null,
            "rated": rated.map { .object(["at": milliseconds($0.ratedAt), "value": $0.rating.map { .number(Double($0)) } ?? .null]) } ?? .null,
            "any_title_watch": .bool(snapshot.watched.contains { $0.item.id == push.id }),
            "unknown_or_newer_title_watch": .bool(snapshot.watched.contains {
                $0.item.id == push.id && ($0.watchedAt.timeIntervalSince1970 <= 0 || $0.watchedAt > push.at)
            }),
            "episodes_complete": .bool(snapshot.episodesComplete),
        ]
        return try call(["op": .string("decide"), "remote": .object(remote), "command": .object([
            "kind": .string(push.kind.rawValue), "at": milliseconds(push.at, remote: false), "current": .bool(true),
            "baseline": .bool(push.baseline == true), "episode": .bool(push.season != nil),
            "added": .bool(push.added), "rating": push.rating.map { .number(Double($0)) } ?? .null,
        ])])
    }
}

/// A minute's worth of traffic across the Rust boundary, reported once a minute and then reset.
///
/// Every call encodes a request to JSON, crosses the FFI and decodes a reply, and the callers — a row merge,
/// a tracker event, a retry, a delivery decision — are each in a loop of their own. Nobody can say from a call
/// site how many that adds up to, which is exactly what has to be known before a footprint climbing at a
/// megabyte a second can be blamed on this, or cleared.
private final class Meter: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var bytes = 0
    private var since = Date()

    func note(op: String, bytes count: Int) {
        VisitMeter.shared.syncCoreCall()
        var line: String?
        lock.lock()
        counts[op, default: 0] += 1
        bytes += count
        let elapsed = Date().timeIntervalSince(since)
        if elapsed >= 60 {
            let total = counts.values.reduce(0, +)
            let tally = counts.sorted { $0.value > $1.value }
                .map { "\($0.key) \($0.value)" }
                .joined(separator: ", ")
            line = "sync core: \(total) calls in \(Int(elapsed))s, \(bytes / 1024) KiB across the boundary"
                + " — \(tally)"
            counts.removeAll()
            bytes = 0
            since = Date()
        }
        lock.unlock()
        if let line { DenLog.shared.debug(.library, line) }
    }
}

private let meter = Meter()

/// The den-core calls made by the task that binds it (and the tasks it starts, but not detached ones), by op. The
/// meter above counts the whole process; this counts one path, so a test can say what a stretch of playback costs at
/// the boundary while other tests run beside it.
public final class SyncCoreTally: @unchecked Sendable {
    @TaskLocal public static var current: SyncCoreTally?

    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var boundary = Boundary()

    /// What the calls cost at the boundary: bytes each way, request encoding, the FFI call (den-core's own JSON
    /// parse, the rule and its JSON answer), and decoding the answer.
    public struct Boundary: Sendable {
        public var bytes = 0
        public var encode = Duration.zero
        public var evaluate = Duration.zero
        public var decode = Duration.zero
        public var total: Duration { encode + evaluate + decode }
    }

    public init() {}

    func note(_ op: String, bytes: Int = 0, evaluate: Duration = .zero, decode: Duration = .zero) {
        lock.lock()
        counts[op, default: 0] += 1
        boundary.bytes += bytes
        boundary.evaluate += evaluate
        boundary.decode += decode
        lock.unlock()
    }

    func noteEncode(_ elapsed: Duration) {
        lock.lock()
        boundary.encode += elapsed
        lock.unlock()
    }

    public var cost: Boundary {
        lock.lock()
        defer { lock.unlock() }
        return boundary
    }

    /// The calls so far, by op.
    public var byOp: [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        return counts
    }

    public var total: Int { byOp.values.reduce(0, +) }
}
