@testable import DenKit
import Foundation
import Testing

@Suite("Shared content discovery preferences")
struct ContentDiscoveryPreferencesTests {
    @Test("genre, language, anime and year rules compose")
    func filters() {
        let preferences = ContentDiscoveryPreferences(
            excludedGenreIDs: [35], excludedLanguages: ["fi"], hideAnime: true,
            minimumReleaseYear: 2010
        )
        #expect(preferences.hides(item(id: 1, genres: [35], language: "en", year: "2024-01-01")))
        #expect(preferences.hides(item(id: 2, genres: [18], language: "fi", year: "2024-01-01")))
        #expect(preferences.hides(item(id: 3, genres: [16], language: "ja", year: "2024-01-01")))
        #expect(preferences.hides(item(id: 4, genres: [18], language: "en", year: "2009-01-01")))
        #expect(!preferences.hides(item(id: 5, genres: [16], language: "en", year: "2024-01-01")))
    }

    @Test("adult titles and titles with no poster are always hidden, with no preference set")
    func alwaysOnRules() {
        let preferences = ContentDiscoveryPreferences()
        let adult = item(id: 1, genres: [18], language: "en", year: "2024-01-01", adult: true)
        let noPoster = item(id: 2, genres: [18], language: "en", year: "2024-01-01", poster: nil)
        let plain = item(id: 3, genres: [18], language: "en", year: "2024-01-01")
        #expect(preferences.hides(adult))
        #expect(preferences.hides(noPoster))
        #expect(preferences.visible([adult, noPoster, plain]).map(\.identifier) == [plain.identifier])
    }

    @Test("search keeps a title whose poster has not arrived but never an adult one")
    func missingPosterExemption() {
        let preferences = ContentDiscoveryPreferences()
        let noPoster = item(id: 2, genres: [18], language: "en", year: "2024-01-01", poster: nil)
        let adult = item(id: 1, genres: [18], language: "en", year: "2024-01-01", adult: true, poster: nil)
        #expect(!preferences.hides(noPoster, ignoringMissingPoster: true))
        #expect(preferences.hides(adult, ignoringMissingPoster: true))
    }

    @Test("year floor and hide-watched are applied unless exempted")
    func floorAndWatched() {
        let preferences = ContentDiscoveryPreferences(hideWatched: true, minimumReleaseYear: 2010)
        let old = item(id: 1, genres: [18], language: "en", year: "2001-01-01")
        let seen = item(id: 2, genres: [18], language: "en", year: "2024-01-01")
        #expect(preferences.visible([old, seen], isWatched: { $0 == seen.identifier }).isEmpty)
        #expect(preferences.visible([old, seen], ignoringYearFloor: true,
                                    isWatched: { $0 == seen.identifier }).map(\.identifier) == [old.identifier])
        #expect(preferences.visible([old, seen], ignoringYearFloor: true).count == 2)
    }

    private func item(id: Int, genres: [Int], language: String, year: String, adult: Bool = false,
                      poster: String? = "/poster.jpg") -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .movie), title: "Title",
                  overview: "", posterPath: poster, backdropPath: nil, voteAverage: 0,
                  releaseDate: ISO8601DateFormatter().date(from: "\(year)T00:00:00Z"), genreIDs: genres,
                  originalLanguage: language, adult: adult)
    }
}
