import Foundation

/// The tiers of the reco pipeline, best signal first.
/// Higher raw value = more preferred; the pipeline serves from the highest
/// *available* tier. `.tmdb` is the baseline; `.ai` (M5) slots in above it.
public enum RecoTier: Int, Comparable, Sendable, CaseIterable {
    case tmdb = 0
    case ai = 1
    public static func < (lhs: RecoTier, rhs: RecoTier) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// One tier of the recommendation pipeline. Each tier conforms; the app asks the
/// `RecoPipeline`, which routes to the best available tier.
public protocol RecoProvider: Sendable {
    var tier: RecoTier { get }
    /// Whether this tier can serve right now (e.g. AI key present).
    func isAvailable() async -> Bool
    /// Whether this tier's answers are actually *about* the seed. An account-level tier answers the same list
    /// whatever title you ask about, so a "Because you watched X" row served from it isn't about X at all.
    /// A tier that says `false` is passed over for seeded calls and used only where the aggregate is wanted.
    var servesSeeds: Bool { get }
    /// Recommendations seeded by a title, excluding already-seen items.
    func recommendations(
        for seed: MediaIdentifier,
        excluding: Set<MediaIdentifier>,
        limit: Int
    ) async throws -> [MediaItem]
}

public extension RecoProvider {
    /// Most tiers recommend from the title you name; the exceptions say so.
    var servesSeeds: Bool { true }
}

/// The minimal TMDB surface the baseline tier needs — lets the tier be unit-tested
/// with a fake (no HTTP). `TMDBClient` conforms.
public protocol RelatedTitlesSource: Sendable {
    func recommendations(_ id: MediaIdentifier, page: Int) async throws -> Page<MediaItem>
    func similar(_ id: MediaIdentifier, page: Int) async throws -> Page<MediaItem>
}

extension TMDBClient: RelatedTitlesSource {}
