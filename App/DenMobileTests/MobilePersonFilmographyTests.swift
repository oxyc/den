@testable import Den
import DenKit
import Foundation
import Testing

@Suite("Mobile person filmography")
struct MobilePersonFilmographyTests {
    @Test("credits split by useful roles and the known-for role leads")
    func roleSections() throws {
        let values = [
            entry(1, .movie, "Old Acting", year: 2000, credit: ("Lead", "Acting")),
            entry(2, .tv, "New Acting", year: 2024, credit: ("Self", "Acting")),
            entry(3, .movie, "Direction", year: 2020, credit: ("Director", "Directing")),
            entry(4, .movie, "Script", year: 2021, credit: ("Screenplay", "Writing")),
        ]

        let sections = MobilePersonFilmography.sections(values, knownFor: "Directing")
        #expect(sections.map(\.id) == ["director", "actor", "screenwriter"])
        let acting = try #require(sections.first(where: { $0.id == "actor" }))
        #expect(acting.entries.map(\.item.title) == ["New Acting", "Old Acting"])
    }

    @Test("media filters separate movies and series")
    func mediaFilters() {
        #expect(MobilePersonMediaFilter.movies.includes(.movie))
        #expect(!MobilePersonMediaFilter.movies.includes(.tv))
        #expect(MobilePersonMediaFilter.series.includes(.tv))
        #expect(MobilePersonMediaFilter.all.includes(.movie))
        #expect(MobilePersonMediaFilter.all.includes(.tv))
    }

    private func entry(_ id: Int, _ type: MediaType, _ title: String, year: Int,
                       credit: (role: String, department: String)) -> FilmographyEntry {
        let date = Calendar(identifier: .gregorian).date(from: DateComponents(year: year, month: 1, day: 1))
        return FilmographyEntry(
            item: MediaItem(
                identifier: MediaIdentifier(id, type), title: title, overview: "", posterPath: nil,
                backdropPath: nil, voteAverage: 0, releaseDate: date
            ),
            role: credit.role, department: credit.department
        )
    }
}
