import Foundation

/// Platform-neutral rules that decide which catalog titles appear in discovery surfaces: the profile's
/// genre/language/anime/year/hide-watched preferences plus the rules every profile gets (no adult titles, no
/// title without a poster). tvOS and iPhone both call this one type. Explicit search and the viewer's own
/// activity lists use only the parts they name through the `ignoring…` parameters.
public struct ContentDiscoveryPreferences: Sendable, Equatable {
    public let excludedGenreIDs: Set<Int>
    public let excludedLanguages: Set<String>
    public let hideAnime: Bool
    public let hideWatched: Bool
    public let minimumReleaseYear: Int?

    public init(excludedGenreIDs: some Sequence<Int> = [], excludedLanguages: some Sequence<String> = [],
                hideAnime: Bool = false, hideWatched: Bool = false, minimumReleaseYear: Int? = nil) {
        self.excludedGenreIDs = Set(excludedGenreIDs)
        self.excludedLanguages = Set(excludedLanguages)
        self.hideAnime = hideAnime
        self.hideWatched = hideWatched
        self.minimumReleaseYear = minimumReleaseYear
    }

    /// Adult titles are never shown (a title fetched by id bypasses the list-level adult exclusion). A title
    /// with no poster is incomplete and stays out of discovery lists; `ignoringMissingPoster` keeps one whose
    /// poster has not been fetched yet (search shows results before the posters arrive). `ignoringYearFloor`
    /// keeps older titles, for a franchise shown whole or a title searched by name.
    public func hides(_ item: MediaItem, ignoringYearFloor: Bool = false,
                      ignoringMissingPoster: Bool = false) -> Bool {
        if item.adult { return true }
        if item.posterPath == nil && !ignoringMissingPoster { return true }
        if !ignoringYearFloor, let minimumReleaseYear, let year = item.year, year < minimumReleaseYear { return true }
        if !excludedGenreIDs.isDisjoint(with: item.genreIDs) { return true }
        if let language = item.originalLanguage, excludedLanguages.contains(language) { return true }
        return hideAnime && item.genreIDs.contains(16) && item.originalLanguage == "ja"
    }

    /// A person's filmography shows every credit the provider lists (old, poster-less, any genre) except a title
    /// positively marked adult, so it applies only the shared adult rule.
    public static func visible(filmography credits: [FilmographyEntry]) -> [FilmographyEntry] {
        let rules = ContentDiscoveryPreferences()
        return credits.filter { !rules.hides($0.item, ignoringYearFloor: true, ignoringMissingPoster: true) }
    }

    /// Drops hidden titles and, when `hideWatched` is on and the caller can tell, watched ones.
    public func visible(_ items: [MediaItem], ignoringYearFloor: Bool = false, ignoringMissingPoster: Bool = false,
                        isWatched: ((MediaIdentifier) -> Bool)? = nil) -> [MediaItem] {
        items.filter {
            if hides($0, ignoringYearFloor: ignoringYearFloor, ignoringMissingPoster: ignoringMissingPoster) {
                return false
            }
            guard hideWatched, let isWatched else { return true }
            return !isWatched($0.identifier)
        }
    }
}
