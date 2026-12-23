import DenKit
import Foundation

extension PairedPlaybackPreferences {
    /// The discovery rules these preferences stand for.
    public var discovery: ContentDiscoveryPreferences {
        ContentDiscoveryPreferences(
            excludedGenreIDs: excludedGenreIDs, excludedLanguages: excludedLanguages, hideAnime: hideAnime,
            hideWatched: hideWatched, minimumReleaseYear: minimumReleaseYear
        )
    }

    /// The one discovery filter for every iPhone surface. Before the preferences have loaded the profile-independent
    /// rules (no adult titles, no title without a poster) still apply.
    public static func visibleDiscovery(
        _ items: [MediaItem], preferences: PairedPlaybackPreferences?, ignoringYearFloor: Bool = false,
        isWatched: @escaping (MediaIdentifier) -> Bool
    ) -> [MediaItem] {
        (preferences?.discovery ?? ContentDiscoveryPreferences())
            .visible(items, ignoringYearFloor: ignoringYearFloor, isWatched: isWatched)
    }
}
