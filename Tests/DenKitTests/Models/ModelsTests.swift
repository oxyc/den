import Foundation
import Testing
@testable import DenKit

@Suite("Domain models")
struct ModelsTests {
    @Test("MediaType exposes path segment + display name")
    func test_mediaType() {
        #expect(MediaType.movie.pathSegment == "movie")
        #expect(MediaType.tv.displayName == "Series")
        #expect(MediaType.person.displayName == "Person")
        #expect(MediaType.allCases.count == 3)
    }

    @Test("IMDbID validates the tt-prefix")
    func test_imdbID() {
        #expect(IMDbID("tt0137523")?.rawValue == "tt0137523")
        #expect(IMDbID("0137523") == nil)
        #expect(IMDbID("tt") == nil)
        #expect(IMDbID(nil) == nil)
    }

    @Test("TMDBID round-trips through Codable")
    func test_tmdbID_codable() throws {
        let data = try JSONEncoder().encode(TMDBID(550))
        #expect(String(decoding: data, as: UTF8.self) == "550")
        #expect(try JSONDecoder().decode(TMDBID.self, from: Data("42".utf8)) == TMDBID(42))
    }

    @Test("MediaItem derives the year from the release date")
    func test_mediaItem_year() {
        let withDate = MediaItem(identifier: MediaIdentifier(1, .movie), title: "X", overview: "",
                                 posterPath: nil, backdropPath: nil, voteAverage: 0,
                                 releaseDate: TMDBDate.parse("1999-10-15"))
        #expect(withDate.year == 1999)
        let noDate = MediaItem(identifier: MediaIdentifier(2, .movie), title: "Y", overview: "",
                               posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil)
        #expect(noDate.year == nil)
    }

    @Test("MediaDetail.asItem projects to a summary")
    func test_mediaDetail_asItem() {
        let detail = MediaDetail(identifier: MediaIdentifier(550, .movie), title: "Fight Club",
                                 overview: "o", tagline: nil, posterPath: "/p.jpg", backdropPath: nil,
                                 voteAverage: 8.4, releaseDate: TMDBDate.parse("1999-10-15"),
                                 genres: [Genre(id: 18, name: "Drama")], runtime: 139, status: nil,
                                 homepage: nil, seasons: [])
        let item = detail.asItem
        #expect(item.identifier == detail.identifier)
        #expect(item.genreIDs == [18])
        #expect(item.year == 1999)
    }

    @Test("SearchItem id is stable + type-qualified")
    func test_searchItem_id() {
        let m = SearchItem.media(MediaItem(identifier: MediaIdentifier(550, .movie), title: "X", overview: "",
                                           posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil))
        let p = SearchItem.person(Person(id: TMDBID(287), name: "Brad Pitt", biography: "", profilePath: nil,
                                         knownForDepartment: nil, birthday: nil, placeOfBirth: nil))
        #expect(m.id == "movie-550")
        #expect(p.id == "person-287")
    }

    @Test("Credits.topCast caps + sorts by billing order")
    func test_credits_topCast() {
        let cast = [
            CastMember(id: TMDBID(3), name: "C", character: "", profilePath: nil, order: 2),
            CastMember(id: TMDBID(1), name: "A", character: "", profilePath: nil, order: 0),
            CastMember(id: TMDBID(2), name: "B", character: "", profilePath: nil, order: 1),
        ]
        let credits = Credits(cast: cast, crew: [])
        #expect(credits.topCast(2).map(\.name) == ["A", "B"])
        #expect(credits.director == nil)
    }
}
