import Foundation

/// What discovery the active profile's content policy permits. Both Apple apps gate on this, and it is the rule Den
/// Web keys on (`failsClosed` in `src/lib/contentPolicy.ts`): it follows the policy, never the profile's role, so a
/// Visitor under an Owner policy that refuses unrated titles is held to it as a Kid is.
///
/// - `everything`: every source lists titles - TMDB's lists and search, catalog add-ons, people.
/// - `eligibleOnly`: only den-atlas's policy-scoped feeds and search (`TitleSearchEngine.eligibleStream`), which
///   filter before they rank and page. TMDB's lists and other add-ons' catalogs carry no maturity evidence, so they
///   answer empty (`TMDBClient.withholdsTitleLists`), and search finds titles only. A single chosen title's own
///   lookups (detail, episodes) still pass; the policy is enforced again where it is opened and played.
public enum DiscoveryAccess: Sendable, Equatable {
    case everything
    case eligibleOnly

    public init(_ policy: AtlasAccessPolicy) {
        self = policy.failsClosed ? .eligibleOnly : .everything
    }
}
