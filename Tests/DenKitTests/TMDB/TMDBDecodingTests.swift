import Foundation
import Testing
@testable import DenKit

/// Contract / golden tests (TESTING §5): decode the recorded fixtures and assert
/// the mapped domain models. Required fields are non-optional so a dropped upstream
/// key throws `DecodingError` — the negative fixture proves it.
@Suite("TMDB decoding")
struct TMDBDecodingTests {
    let decoder = JSONDecoder.tmdb

    @Test("movie detail maps title, runtime, genres, year")
    func test_decode_movieDetail() throws {
        let dto = try decoder.decode(TMDBWire.MovieDetail.self, from: try Fixtures.data("tmdb/movie_550.json"))
        let detail = dto.toDetail(region: nil)
        #expect(detail.identifier == MediaIdentifier(550, .movie))
        #expect(detail.title == "Fight Club")
        #expect(detail.runtime == 139)
        #expect(detail.genres == [Genre(id: 18, name: "Drama")])
        #expect(detail.year == 1999)
        #expect(detail.tagline == "Synthetic tagline")
        #expect(detail.homepage == nil)   // empty string → nil
    }

    @Test("series detail maps seasons and representative runtime")
    func test_decode_seriesDetail() throws {
        let dto = try decoder.decode(TMDBWire.TVDetail.self, from: try Fixtures.data("tmdb/tv_1399.json"))
        let detail = dto.toDetail(region: nil)
        #expect(detail.identifier == MediaIdentifier(1399, .tv))
        #expect(detail.title == "Game of Thrones")
        #expect(detail.runtime == 60)
        #expect(detail.seasons.count == 2)
        #expect(detail.seasons.first?.episodeCount == 10)
        #expect(detail.year == 2011)
        #expect(detail.lastEpisodeToAir == EpisodeCoord(season: 2, episode: 10))
    }

    @Test("credits map cast order + director")
    func test_decode_credits() throws {
        let dto = try decoder.decode(TMDBWire.CreditsResponse.self, from: try Fixtures.data("tmdb/movie_550_credits.json"))
        let credits = dto.toCredits()
        #expect(credits.director?.name == "David Fincher")
        #expect(credits.topCast(2).map(\.name) == ["Edward Norton", "Brad Pitt"])
        #expect(credits.cast.first?.character == "The Narrator")
        #expect(credits.writers.map(\.name) == ["Jim Uhls"])
    }

    @Test("series detail decodes created_by as creators; a movie has none")
    func test_decode_seriesCreators() throws {
        let series = try decoder.decode(TMDBWire.TVDetail.self, from: try Fixtures.data("tmdb/tv_1399.json"))
            .toDetail(region: nil)
        #expect(series.creators.map(\.name) == ["David Benioff", "D. B. Weiss"])
        #expect(series.creators.map(\.id) == [TMDBID(9813), TMDBID(228068)])
        #expect(series.creators.allSatisfy { $0.job == "Creator" })

        let movie = try decoder.decode(TMDBWire.MovieDetail.self, from: try Fixtures.data("tmdb/movie_550.json"))
            .toDetail(region: nil)
        #expect(movie.creators.isEmpty)
        // A movie payload is not a series: the TV branch must reject it rather than invent an empty series.
        #expect(throws: DecodingError.self) {
            _ = try decoder.decode(TMDBWire.TVDetail.self, from: try Fixtures.data("tmdb/movie_550.json"))
        }
    }

    @Test("created_by drops unnamed, id-less and repeated creators; absent or empty is no creators")
    func test_decode_seriesCreatorsFailureModes() throws {
        func creators(_ createdBy: String) throws -> [CrewMember] {
            let json = """
            {"id":1,"name":"S","overview":"","vote_average":0,"genres":[],"seasons":[]\(createdBy)}
            """
            return try decoder.decode(TMDBWire.TVDetail.self, from: Data(json.utf8)).toDetail(region: nil).creators
        }
        #expect(try creators("").isEmpty)
        #expect(try creators(#","created_by":null"#).isEmpty)
        #expect(try creators(#","created_by":[]"#).isEmpty)
        let messy = try creators(#"""
        ,"created_by":[{"id":7,"name":"Ann"},{"id":8,"name":""},{"id":9},{"name":"No Id"},{"id":7,"name":"Ann"}]
        """#)
        #expect(messy.map(\.name) == ["Ann"])
    }

    @Test("writers are the Screenplay, Writer and Story jobs, once per person, named only")
    func test_credits_writers() {
        func crew(_ id: Int, _ name: String, _ job: String) -> CrewMember {
            CrewMember(id: TMDBID(id), name: name, job: job, department: "Writing", profilePath: nil)
        }
        let credits = Credits(cast: [], crew: [
            crew(1, "Dir", "Director"), crew(2, "Scr", "Screenplay"), crew(3, "Wri", "Writer"),
            crew(4, "Sto", "Story"), crew(2, "Scr", "Story"), crew(5, "Nov", "Novel"),
            crew(6, "Tel", "Teleplay"), crew(7, "", "Writer"),
        ])
        #expect(credits.writers.map(\.id) == [TMDBID(2), TMDBID(3), TMDBID(4)])
        #expect(Credits(cast: [], crew: []).writers.isEmpty)
    }

    @Test("external ids resolve imdb id, and absent imdb → nil")
    func test_decode_externalIDs() throws {
        let present = try decoder.decode(TMDBWire.ExternalIDsResponse.self, from: try Fixtures.data("tmdb/movie_550_external_ids.json")).toExternalIDs()
        #expect(present.imdb?.rawValue == "tt0137523")

        let absent = try decoder.decode(TMDBWire.ExternalIDsResponse.self, from: try Fixtures.data("tmdb/movie_no_imdb_external_ids.json")).toExternalIDs()
        #expect(absent.imdb == nil)
    }

    @Test("multi-search skips unknown media types, keeps order")
    func test_decode_multiSearch() throws {
        let paged = try decoder.decode(TMDBWire.Paged<TMDBWire.MultiItem>.self, from: try Fixtures.data("tmdb/search_multi.json"))
        let items = paged.results.compactMap { $0.toSearchItem() }
        #expect(items.count == 3)   // the "collection" row is dropped
        guard case .media(let movie) = items[0] else { Issue.record("expected movie"); return }
        #expect(movie.identifier == MediaIdentifier(550, .movie))
        guard case .media(let series) = items[1] else { Issue.record("expected tv"); return }
        #expect(series.mediaType == .tv)
        guard case .person(let p) = items[2] else { Issue.record("expected person"); return }
        #expect(p.name == "Brad Pitt")
    }

    @Test("person + combined credits dedupe and map roles")
    func test_decode_personFilmography() throws {
        let person = try decoder.decode(TMDBWire.PersonDetail.self, from: try Fixtures.data("tmdb/person_287.json")).toPerson()
        #expect(person.name == "Brad Pitt")
        #expect(person.knownForDepartment == "Acting")

        let combined = try decoder.decode(TMDBWire.CombinedCreditsResponse.self, from: try Fixtures.data("tmdb/person_287_combined_credits.json"))
        let entries = (combined.cast + combined.crew).compactMap { $0.toEntry() }
        #expect(entries.contains { $0.role == "Tyler Durden" })
        #expect(entries.contains { $0.role == "Producer" })
    }

    @Test("season episodes decode stills + air dates")
    func test_decode_seasonEpisodes() throws {
        let season = try decoder.decode(TMDBWire.SeasonDetail.self, from: try Fixtures.data("tmdb/tv_1399_season_1.json"))
        let episodes = season.episodes.map { $0.toEpisode() }
        #expect(episodes.count == 2)
        #expect(episodes.first?.name == "Winter Is Coming")
        #expect(episodes.first?.runtime == 62)
    }

    // Negative fixture — a dropped required field must throw, loudly.
    @Test("missing required field throws DecodingError")
    func test_decode_negativeFixtureThrows() throws {
        let data = try Fixtures.data("tmdb/bad_movie.json")
        #expect(throws: DecodingError.self) {
            _ = try decoder.decode(TMDBWire.MovieDetail.self, from: data)
        }
    }

    @Test("a broken row in a paged list is dropped, not fatal — the grid survives")
    func test_paged_lossyPerElement() throws {
        let json = """
        {"page":1,"total_pages":1,"results":[
          {"id":550,"title":"Fight Club","overview":"x","vote_average":8.4,"vote_count":27000},
          {"title":"broken — no id"},
          {"id":551,"title":"Se7en","overview":"y","vote_average":8.3}
        ]}
        """
        let paged = try decoder.decode(TMDBWire.Paged<TMDBWire.MovieListItem>.self, from: Data(json.utf8))
        #expect(paged.results.map(\.title) == ["Fight Club", "Se7en"])   // id-less row dropped; rest survive
        #expect(paged.results.first?.toItem().voteCount == 27_000)
    }

    @Test("null vote_average/overview are tolerated — the title still appears")
    func test_listItem_tolerantNullFields() throws {
        let json = #"{"id":552,"title":"T","vote_average":null,"overview":null}"#
        let item = try decoder.decode(TMDBWire.MovieListItem.self, from: Data(json.utf8)).toItem()
        #expect(item.voteAverage == 0)
        #expect(item.overview == "")
    }
}
