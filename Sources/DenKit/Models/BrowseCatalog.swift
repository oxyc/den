import Foundation

/// The Movies and Series tabs' rows after their leading shelves (`HomeDiscoveryCatalog.browseSpecs`): three
/// "Because you watch <Genre>" rows from the library's taste, then the type's deep category tail without those
/// genres or any genre the household hides. The TV and the phone both build the tab from here.
public enum BrowseCatalog {
    /// The genres the taste head shows: the library's top three for this type, else the first three explore genres
    /// until it has taste, minus hidden genres. `personalized` says which, so the rows can be headed for it.
    public static func genreIDs(for mediaType: MediaType, records: [LibraryRecord],
                                labels: [MediaIdentifier: IndexRecord] = [:],
                                hiddenGenres: Set<Int>) -> (ids: [Int], personalized: Bool) {
        let top = LibraryInsights.topGenres(records, labels: labels, mediaType: mediaType, limit: 3)
        let ids = top.isEmpty ? GenreCatalog.exploreChips(mediaType).prefix(3).map(\.id) : top
        return (ids.filter { !hiddenGenres.contains($0) }, !top.isEmpty)
    }

    /// The taste head as rows: "Because you watch Thriller" with taste, else the genre's own name. Each pages that
    /// one genre (atlas's filter first, TMDB discover behind it), and admits only titles whose primary genre it is.
    public static func genreRows(for mediaType: MediaType, records: [LibraryRecord],
                                 labels: [MediaIdentifier: IndexRecord] = [:],
                                 hiddenGenres: Set<Int>) -> [DiscoveryCategory] {
        let head = genreIDs(for: mediaType, records: records, labels: labels, hiddenGenres: hiddenGenres)
        return head.ids.compactMap { id in
            guard let name = GenreCatalog.name(id, mediaType) else { return nil }
            return DiscoveryCategory(
                id: "genre-\(id)", title: head.personalized ? "Because you watch \(name)" : name,
                heading: head.personalized ? .becauseGenre(name)
                    : .category("genre", label: name, mediaType: mediaType, fallback: name),
                mediaType: mediaType, source: .discover(DiscoverQuery(mediaType: mediaType, genres: [id]))
            )
        }
    }

    // The tab's inputs are each a separate fact the caller holds; bundling them would only rename them.
    // swiftlint:disable function_parameter_count
    /// The deep, endless category tail, taste-ordered, without a genre already shown as a taste row or one the
    /// household hides, and without a row whose id is already on the tab (`shownRowIDs`).
    public static func tail(for mediaType: MediaType, records: [LibraryRecord],
                            labels: [MediaIdentifier: IndexRecord] = [:], hiddenGenres: Set<Int>,
                            subgenres: [String], moods: [String], minYear: Int?, currentYear: Int,
                            shownRowIDs: Set<String> = []) -> [DiscoveryCategory] {
        let shown = Set(genreIDs(for: mediaType, records: records, labels: labels, hiddenGenres: hiddenGenres).ids)
        return DiscoveryCatalog.categories(
            for: mediaType, currentYear: currentYear,
            preferredGenreIDs: LibraryInsights.topGenres(records, labels: labels, mediaType: mediaType, limit: 3),
            subgenreLabels: subgenres, moodLabels: moods, minYear: minYear
        ).filter { category in
            guard !shownRowIDs.contains(category.id) else { return false }
            if case .discover(let query) = category.source, query.genres.count == 1 {
                return !shown.contains(query.genres[0]) && !hiddenGenres.contains(query.genres[0])
            }
            return true
        }
    }
    // swiftlint:enable function_parameter_count
}
