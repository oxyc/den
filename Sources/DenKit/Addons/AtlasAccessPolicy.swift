import Foundation
import Synchronization

/// The content policy of the profile asking, as den-atlas takes it (`src/maturity.rs`): `maximumAge` 0-18 or
/// absent, `unknownRatings` allow|block, an explicit `region`, and for Kid discovery a `kidAudience` gate.
///
/// Atlas filters before ranking and pagination and folds every field into its cache identity, so the same fields
/// are what this client keys its own caches on. An unrestricted policy puts nothing on the wire, which keeps the
/// legacy request (and its cached answers) byte-identical.
public struct AtlasAccessPolicy: Sendable, Hashable {
    public enum UnknownRatings: String, Sendable { case allow, block }
    /// Which intended-audience evidence a Kid catalogue accepts: `child`, or `child-or-teen` for a 12+ Kid.
    public enum KidAudience: String, Sendable {
        case child
        case childOrTeen = "child-or-teen"
    }

    public let maximumAge: Int?
    public let unknownRatings: UnknownRatings
    public let region: String?
    public let kidAudience: KidAudience?

    public init(maximumAge: Int?, unknownRatings: UnknownRatings, region: String? = nil,
                kidAudience: KidAudience? = nil) {
        self.maximumAge = maximumAge.map { min(max(0, $0), 18) }
        self.unknownRatings = unknownRatings
        self.region = region.flatMap(Self.normalizedRegion)
        self.kidAudience = kidAudience
    }

    public static let unrestricted = AtlasAccessPolicy(maximumAge: nil, unknownRatings: .allow)

    /// Age safety: a ceiling, or unrated titles refused.
    public var isAgeRestricted: Bool { maximumAge != nil || unknownRatings == .block }
    /// Anything atlas would filter on.
    public var isRestricted: Bool { isAgeRestricted || kidAudience != nil }
    /// Unchecked discovery is hidden: unrated titles are refused, or the policy is a Kid catalogue (any audience, even
    /// with unrated titles allowed - atlas's Kid gate needs audience evidence an unchecked title cannot carry). Then
    /// the sources that carry no maturity evidence at all - TMDB lists, other addons' catalogs, recommendation tiers -
    /// are hidden. A non-Kid policy that admits unrated titles (an Owner's migrated ceiling) keeps them, and is still
    /// held to its ceiling where a title is opened or played.
    public var failsClosed: Bool { unknownRatings == .block || kidAudience != nil }

    /// Drop the Kid audience gate only for routes whose contract explicitly evaluates numeric age alone.
    public func withoutAudienceGate() -> AtlasAccessPolicy {
        AtlasAccessPolicy(maximumAge: maximumAge, unknownRatings: unknownRatings, region: region, kidAudience: nil)
    }

    /// The same policy naming `region`, whose certifications atlas reads (Den Web's `contentPolicyFor`).
    public func withRegion(_ region: String?) -> AtlasAccessPolicy {
        AtlasAccessPolicy(maximumAge: maximumAge, unknownRatings: unknownRatings, region: region,
                          kidAudience: kidAudience)
    }

    /// The query parameters atlas reads on its GET routes; empty when unrestricted.
    public var queryItems: [URLQueryItem] {
        wireFields.map { URLQueryItem(name: $0.0, value: $0.1) }
    }

    /// The same fields as `POST /recommend` takes them, in its JSON body.
    public var bodyFields: [String: Any] {
        var fields: [String: Any] = [:]
        for (name, value) in wireFields { fields[name] = name == "maximumAge" ? Int(value) ?? 0 : value }
        return fields
    }

    /// A stable string naming this policy, for client-side cache keys and memo tables. Unrestricted is the empty
    /// string so a legacy key is unchanged.
    public var cacheIdentity: String {
        guard isRestricted else { return "" }
        return wireFields.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
    }

    private var wireFields: [(String, String)] {
        guard isRestricted else { return [] }
        var fields: [(String, String)] = []
        if let maximumAge { fields.append(("maximumAge", String(maximumAge))) }
        fields.append(("unknownRatings", unknownRatings.rawValue))
        if let region { fields.append(("region", region)) }
        if let kidAudience { fields.append(("kidAudience", kidAudience.rawValue)) }
        return fields
    }

    private static func normalizedRegion(_ value: String) -> String? {
        let code = value.uppercased()
        return code.count == 2 && code.allSatisfy({ $0.isASCII && $0.isLetter }) ? code : nil
    }
}

/// The active profile's policy, readable from any task at request time. The app updates it when the profile
/// changes; every atlas request reads it as it is built, so a request can never carry the previous profile's
/// policy and a cache keyed on the URL (or on `cacheIdentity`) never holds one profile's answer under another's.
public final class AtlasPolicyScope: Sendable {
    private let policy: Mutex<AtlasAccessPolicy>
    private let region: @Sendable () -> String?

    /// `region` is read per request: only a restricted policy carries it (an unrestricted request stays legacy).
    public init(_ policy: AtlasAccessPolicy = .unrestricted, region: @escaping @Sendable () -> String? = { nil }) {
        self.policy = Mutex(policy)
        self.region = region
    }

    public var current: AtlasAccessPolicy {
        let base = policy.withLock { $0 }
        return base.isRestricted ? base.withRegion(region() ?? base.region) : base
    }

    public func set(_ policy: AtlasAccessPolicy) {
        self.policy.withLock { $0 = policy }
    }
}
