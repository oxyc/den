import CryptoKit
import DenKit
import Foundation

/// Resolves exact-title metadata only after the currently active paired-profile authority admits the title.
///
/// A restricted profile never sends a metadata request merely because an episode row named an id. An authenticated
/// per-Kid approval admits that exact id; otherwise Atlas must first return evidence accepted by the profile policy.
/// Every await is fenced by the authority revision, so a result from a replaced profile cannot be published.
@MainActor
public final class PairedTitleMetadataResolver {
    public struct Policy: Sendable, Equatable {
        public let maximumAge: Int?
        public let unknownRatings: ProfileDirectory.UnknownRatings

        /// Captured from the authenticated profile role, never inferred by the Atlas request after an await.
        /// A Kid below 12 uses the child band; every other Kid uses Atlas's child-or-teen band.
        public let kidAudience: AtlasAccessPolicy.KidAudience?
        /// The asking profile's watch region, named on the atlas request; set per lookup by the profile's own runtime.
        public let region: String?

        public init(maximumAge: Int?, unknownRatings: ProfileDirectory.UnknownRatings,
                    kidAudience: AtlasAccessPolicy.KidAudience? = nil, region: String? = nil) {
            self.maximumAge = maximumAge.map { min(max(0, $0), 18) }
            self.unknownRatings = unknownRatings
            self.kidAudience = kidAudience
            self.region = region
        }

        fileprivate var asKid: Self {
            Self(maximumAge: maximumAge, unknownRatings: unknownRatings,
                 kidAudience: (maximumAge ?? 18) < 12 ? .child : .childOrTeen, region: region)
        }

        func inRegion(_ region: String?) -> Self {
            Self(maximumAge: maximumAge, unknownRatings: unknownRatings, kidAudience: kidAudience, region: region)
        }

        public var atlasAccessPolicy: AtlasAccessPolicy {
            AtlasAccessPolicy(
                maximumAge: maximumAge,
                unknownRatings: unknownRatings == .block ? .block : .allow,
                region: region,
                kidAudience: kidAudience
            )
        }

        fileprivate func admits(_ evidence: AtlasTitleMaturity?) -> Bool {
            guard let evidence else { return unknownRatings == .allow }
            if let eligible = evidence.eligible { return eligible }
            // A Kid audience/veto decision cannot be reconstructed from the numeric age. Treat an older Atlas
            // response as unknown under the captured policy instead of silently weakening the direct-title gate.
            if kidAudience != nil { return unknownRatings == .allow }
            guard let minimumAge = evidence.minimumAge else { return unknownRatings == .allow }
            guard let maximumAge else { return true }
            return minimumAge <= maximumAge
        }
    }

    /// A stable, non-secret policy digest stored beside profile-scoped display metadata. Exact-title approvals are
    /// tracked separately per title, so an unrelated approval edit does not invalidate every cached title.
    public struct Scope: Sendable, Equatable {
        public let rawValue: String
        public let permitsLibraryFallback: Bool

        fileprivate init(_ authority: Authority) {
            let canonical: String
            switch authority {
            case .inactive:
                canonical = "inactive"
                permitsLibraryFallback = false
            case .unrestricted(let identity):
                canonical = "unrestricted:\(identity)"
                permitsLibraryFallback = true
            case .ceiling(let identity, let ceiling, let region):
                canonical = "ceiling:\(identity):\(ceiling):\(region ?? "-")"
                permitsLibraryFallback = false
            case .kid(let identity, let policy, _):
                permitsLibraryFallback = false
                canonical = "kid:\(identity):\(policy.maximumAge.map(String.init) ?? "-")"
                    + ":\(policy.unknownRatings.rawValue):\(policy.kidAudience?.rawValue ?? "-")"
            }
            rawValue = SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
        }

    }

    /// Authority for whole-presentation caches. Unlike `Scope`, this includes every exact Kid approval and the
    /// maturity-provider generation: saved Home rows must never reopen after either authority is replaced.
    public struct PresentationCacheScope: Sendable, Equatable {
        public let rawValue: String

        fileprivate init(_ authority: Authority, maturityProviderRevision: UInt64) {
            let canonical: String
            switch authority {
            case .inactive:
                canonical = "inactive"
            case .unrestricted(let identity):
                canonical = "unrestricted:\(identity)"
            case .ceiling(let identity, let ceiling, let region):
                canonical = "ceiling:\(identity):\(ceiling):\(region ?? "-")"
            case .kid(let identity, let policy, let approved):
                let exact = approved.sorted {
                    ($0.mediaType.rawValue, $0.id.rawValue) < ($1.mediaType.rawValue, $1.id.rawValue)
                }.map { "\($0.mediaType.rawValue):\($0.id.rawValue)" }.joined(separator: ",")
                canonical = "kid:\(identity):\(policy.maximumAge.map(String.init) ?? "-")"
                    + ":\(policy.unknownRatings.rawValue):\(policy.kidAudience?.rawValue ?? "-"):\(exact)"
                    + ":provider:\(maturityProviderRevision)"
            }
            rawValue = SHA256.hash(data: Data(canonical.utf8))
                .map { String(format: "%02x", $0) }.joined()
        }
    }

    public struct PresentationAuthorization: Sendable, Equatable {
        public let scope: Scope
        /// Nil means unrestricted. A set means only these exact approvals are durable; policy-admitted titles
        /// must be revalidated by Atlas during each fresh control pass before rich fields are shown.
        public let approved: Set<MediaIdentifier>?
    }

    public typealias DetailLookup = @Sendable (MediaIdentifier) async -> MediaDetail?
    public typealias ItemLookup = @Sendable (MediaIdentifier) async -> MediaItem?
    public typealias MaturityLookup = @Sendable (MediaIdentifier, Policy) async -> AtlasTitleMaturity?

    public enum ItemResolution: Sendable, Equatable {
        case authorized(MediaItem)
        case denied
        case retryable
    }

    fileprivate enum Authority: Equatable {
        case inactive
        case unrestricted(identity: String)
        /// A household without profiles whose legacy `den.maturityCeiling` is set: every title is admitted only
        /// after its ratings (the US one and the one in `region`) clear the ceiling, as on the TV.
        case ceiling(identity: String, ceiling: String, region: String?)
        case kid(identity: String, policy: Policy, approved: Set<MediaIdentifier>)
    }

    private struct Permission {
        let revision: UInt64
        let titleRevision: UInt64
        let maturityProviderRevision: UInt64?
    }

    private let detailLookup: DetailLookup?
    private let itemLookup: ItemLookup?
    private let maturityLookup: MaturityLookup?
    private var authority = Authority.inactive
    /// SwiftUI reads these digests many times while laying out Home, so compute both once per authority replacement.
    /// `cachedScope` is policy-only for selective live metadata reuse; the presentation cache scope is exact and
    /// provider-generation-bound.
    private var cachedScope: Scope?
    private var cachedPresentationCacheScope: PresentationCacheScope?
    /// Global revision for profile/policy replacement. Approval-only edits advance only the changed title epochs.
    private var revision: UInt64 = 0
    private var titleRevisions: [MediaIdentifier: UInt64] = [:]
    /// Changes whenever the shell replaces Atlas. It is separate from the profile/policy revision so exact Owner
    /// approvals remain provider-independent while every permission that consumed Atlas evidence is retired.
    private var maturityProviderRevision: UInt64 = 0

    public init(detail: DetailLookup? = nil, item: ItemLookup? = nil, maturity: MaturityLookup? = nil) {
        detailLookup = detail
        itemLookup = item
        maturityLookup = maturity
    }

    public func activateUnrestricted(identity: String) -> Scope {
        replace(with: .unrestricted(identity: identity))
    }

    /// Legacy household authority. A nil or non-restricting `ceiling` is exactly `activateUnrestricted`.
    public func activateLegacy(identity: String, ceiling: String?, region: String?) -> Scope {
        guard let ceiling, ParentalRatings.allowedLevel(ceiling: ceiling) != nil else {
            return activateUnrestricted(identity: identity)
        }
        return replace(with: .ceiling(identity: identity, ceiling: ceiling, region: region?.uppercased()))
    }

    /// `gatesAudience: false` is a Visitor: the Owner's numeric policy with no Kid audience band, as on tvOS.
    public func activateKid(identity: String, policy: Policy,
                            approved: Set<MediaIdentifier>, gatesAudience: Bool = true) -> Scope {
        replace(with: .kid(identity: identity, policy: gatesAudience ? policy.asKid : policy, approved: approved))
    }

    public func deactivate() {
        _ = replace(with: .inactive)
    }

    /// Bind subsequent maturity permissions and cache scopes to the shell's exact Atlas generation. A late answer
    /// from an earlier provider fails its resolver fence before it can reach a library admission.
    @discardableResult
    public func replaceMaturityProvider(revision next: UInt64) -> Scope? {
        guard maturityProviderRevision != next else { return cachedScope }
        maturityProviderRevision = next
        cacheScopes()
        return cachedScope
    }

    public func currentScope() -> Scope? {
        cachedScope
    }

    /// The policy discovery lists under, as den-atlas takes it: a Kid's with its audience band, a Visitor's Owner
    /// policy without one. A household without profiles is unrestricted even under its legacy ceiling, which stops a
    /// title where it opens and plays, as on the TV. nil while no authority is active.
    public var discoveryPolicy: AtlasAccessPolicy? {
        switch authority {
        case .inactive: nil
        case .unrestricted, .ceiling: .unrestricted
        case .kid(_, let policy, _): policy.atlasAccessPolicy
        }
    }

    public func currentPresentationCacheScope() -> PresentationCacheScope? {
        cachedPresentationCacheScope
    }

    public func presentationAuthorization() -> PresentationAuthorization? {
        switch authority {
        case .inactive:
            nil
        case .unrestricted:
            cachedScope.map { PresentationAuthorization(scope: $0, approved: nil) }
        case .ceiling:
            cachedScope.map { PresentationAuthorization(scope: $0, approved: []) }
        case .kid(_, _, let approved):
            cachedScope.map { PresentationAuthorization(scope: $0, approved: approved) }
        }
    }

    public func isExplicitlyAuthorized(_ id: MediaIdentifier) -> Bool {
        switch authority {
        case .inactive, .ceiling: false
        case .unrestricted: true
        case .kid(_, _, let approved): approved.contains(id)
        }
    }

    /// Exact Owner approvals in the active Kid authority. Search resolves only this bounded set beside Atlas's
    /// policy-filtered results, and can therefore restore an over-policy title without weakening the Atlas query.
    public func explicitlyAuthorizedIdentifiers() -> Set<MediaIdentifier> {
        Self.approvals(authority)
    }

    /// Revalidates an exact title against the live authority without fetching rich metadata. Call this before a
    /// mutation that receives retained caller metadata, then repeat the session generation fence after the await.
    public func authorizes(_ id: MediaIdentifier) async -> Bool {
        await permission(for: id) != nil
    }

    public func resolve(_ id: MediaIdentifier) async -> MediaDetail? {
        guard id.id.rawValue > 0, let detailLookup else { return nil }
        guard let permission = await permission(for: id) else { return nil }
        let detail = await detailLookup(id)
        guard isCurrent(permission.revision, titleRevision: permission.titleRevision,
                        maturityProviderRevision: permission.maturityProviderRevision, id: id),
              detail?.identifier == id else { return nil }
        return detail
    }

    public func resolveItem(_ id: MediaIdentifier) async -> MediaItem? {
        if case .authorized(let item) = await resolveItemResult(id) { return item }
        return nil
    }

    /// Keeps an authenticated policy denial distinct from an authorized display lookup that could not complete.
    /// Retained Detail uses this to show the parental notice only for an actual policy answer.
    public func resolveItemResult(_ id: MediaIdentifier) async -> ItemResolution {
        guard id.id.rawValue > 0 else { return .denied }
        guard let permission = await permission(for: id) else { return .denied }
        let item: MediaItem?
        if let itemLookup {
            item = await itemLookup(id)
        } else {
            item = await detailLookup?(id)?.asItem
        }
        guard isCurrent(permission.revision, titleRevision: permission.titleRevision,
                        maturityProviderRevision: permission.maturityProviderRevision, id: id) else {
            return .retryable
        }
        guard let item, item.identifier == id else { return .retryable }
        return .authorized(item)
    }

    /// Route `model`'s display lookups and admissions through this resolver: a title is looked up, or only admitted,
    /// once the active authority allows it, and admitted for the scope it was asked under.
    public func present(_ model: LibraryModel) {
        model.resolveDisplay = { [weak model] id in
            guard let expectedAuthority = await model?.presentationAuthorityRevision(for: id) else { return nil }
            guard let item = await self.resolveItem(id), let scope = await self.currentScope() else { return nil }
            guard await model?.admitPresentation(
                id, scope: scope, ifCurrent: expectedAuthority
            ) != nil else { return nil }
            return item
        }
        model.authorizeDisplay = { [weak model] id in
            guard let expectedAuthority = await model?.presentationAuthorityRevision(for: id) else { return false }
            guard await self.authorizes(id), let scope = await self.currentScope() else { return false }
            return await model?.admitPresentation(
                id, scope: scope, ifCurrent: expectedAuthority
            ) != nil
        }
    }

    private func replace(with next: Authority) -> Scope {
        if authority == next {
            return cachedScope ?? Scope(next)
        }
        let prior = authority
        if Self.policyIdentity(prior) != Self.policyIdentity(next) {
            revision &+= 1
            titleRevisions.removeAll()
        } else {
            let changed = Self.approvals(prior).symmetricDifference(Self.approvals(next))
            for id in changed { titleRevisions[id, default: 0] &+= 1 }
        }
        authority = next
        cacheScopes()
        return cachedScope ?? Scope(next)
    }

    private func cacheScopes() {
        if case .inactive = authority {
            cachedScope = nil
            cachedPresentationCacheScope = nil
        } else {
            cachedScope = Scope(authority)
            cachedPresentationCacheScope = PresentationCacheScope(
                authority, maturityProviderRevision: maturityProviderRevision
            )
        }
    }

    private func isCurrent(_ expected: UInt64, titleRevision: UInt64,
                           maturityProviderRevision expectedProvider: UInt64?,
                           id: MediaIdentifier) -> Bool {
        !Task.isCancelled && revision == expected && titleRevisions[id, default: 0] == titleRevision
            && expectedProvider.map { $0 == maturityProviderRevision } != false
    }

    private func permission(for id: MediaIdentifier) async
        -> Permission? {
        let expected = revision
        let expectedTitle = titleRevisions[id, default: 0]
        let held = authority
        switch held {
        case .inactive:
            return nil
        case .unrestricted:
            return Permission(revision: expected, titleRevision: expectedTitle, maturityProviderRevision: nil)
        case .ceiling(_, let ceiling, let region):
            // Ratings that can't be read block the title, as on the TV: with a limit set, a title Den couldn't
            // check is not let through. A title whose ratings were read but don't map is unknown, and admitted.
            guard let detailLookup else { return nil }
            let detail = await detailLookup(id)
            guard isCurrent(expected, titleRevision: expectedTitle, maturityProviderRevision: nil, id: id),
                  let detail, detail.identifier == id,
                  !ParentalRatings.isBlocked(certifications: detail.certifications, region: region,
                                             ceiling: ceiling) else { return nil }
            return Permission(revision: expected, titleRevision: expectedTitle, maturityProviderRevision: nil)
        case .kid(_, let policy, let approved):
            guard !approved.contains(id) else {
                return Permission(revision: expected, titleRevision: expectedTitle, maturityProviderRevision: nil)
            }
            guard let maturityLookup else { return nil }
            let expectedProvider = maturityProviderRevision
            let evidence = await maturityLookup(id, policy)
            guard isCurrent(expected, titleRevision: expectedTitle,
                            maturityProviderRevision: expectedProvider, id: id),
                  policy.admits(evidence) else { return nil }
            return Permission(
                revision: expected, titleRevision: expectedTitle, maturityProviderRevision: expectedProvider
            )
        }
    }

    private static func policyIdentity(_ authority: Authority) -> Scope? {
        if case .inactive = authority { return nil }
        return Scope(authority)
    }

    private static func approvals(_ authority: Authority) -> Set<MediaIdentifier> {
        if case .kid(_, _, let approved) = authority { return approved }
        return []
    }
}
