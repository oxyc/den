import Foundation
import Testing
@testable import DenKit

/// A title's age ratings are kept for every country TMDB lists, not only the one shown, so the parental limit can
/// read both the US rating and the viewer's region.
@Suite("TMDB certifications by country")
struct TMDBCertificationsTests {
    @Test("a movie keeps each country's first non-empty rating")
    func test_movieCertifications() throws {
        let json = """
        {"id": 550, "title": "Fight Club", "overview": "", "vote_average": 8.4, "genres": [],
         "release_dates": {"results": [
            {"iso_3166_1": "US", "release_dates": [{"certification": ""}, {"certification": "R"}]},
            {"iso_3166_1": "fi", "release_dates": [{"certification": "K-18"}]},
            {"iso_3166_1": "SE", "release_dates": [{"certification": ""}]}
         ]}}
        """
        let wire = try JSONDecoder.tmdb.decode(TMDBWire.MovieDetail.self, from: Data(json.utf8))
        let detail = wire.toDetail(region: "FI")
        #expect(detail.certifications == ["US": "R", "FI": "K-18"])
        #expect(detail.certification == "K-18", "the shown rating is still the region's")
    }

    @Test("a movie's country rating is the strictest release rating the limit can place, not the first listed")
    func test_movieStrictestReleaseRating() throws {
        let json = """
        {"id": 603, "title": "The Matrix", "overview": "", "vote_average": 8.2, "genres": [],
         "release_dates": {"results": [
            {"iso_3166_1": "US", "release_dates": [{"certification": "NR"}, {"certification": "PG-13"}, {"certification": "R"}]},
            {"iso_3166_1": "GB", "release_dates": [{"certification": "TBC"}, {"certification": ""}]},
            {"iso_3166_1": "FI", "release_dates": [{"certification": "K-7"}, {"certification": "K-16"}]}
         ]}}
        """
        let wire = try JSONDecoder.tmdb.decode(TMDBWire.MovieDetail.self, from: Data(json.utf8))
        let detail = wire.toDetail(region: "US")
        #expect(detail.certifications == ["US": "R", "GB": "TBC", "FI": "K-16"])
        #expect(detail.certification == "R")
    }

    @Test("the strictest placeable rating wins; with none placeable, the first given; with none given, nil")
    func test_strictestRating() {
        #expect(ParentalRatings.strictest(["NR", "R"], country: "US") == "R")
        #expect(ParentalRatings.strictest(["R", "PG"], country: "us") == "R")
        #expect(ParentalRatings.strictest(["15", "R18", "12A"], country: "GB") == "R18")
        #expect(ParentalRatings.strictest(["NR", "Unrated"], country: "US") == "NR")
        #expect(ParentalRatings.strictest(["", " "], country: "US") == nil)
        #expect(ParentalRatings.strictest(["VM18"], country: "IT") == "VM18", "an unmapped country keeps its first")
    }

    @Test("a series keeps each country's rating")
    func test_seriesCertifications() throws {
        let json = """
        {"id": 1399, "name": "Game of Thrones", "overview": "", "vote_average": 8.4, "genres": [], "seasons": [],
         "content_ratings": {"results": [{"iso_3166_1": "US", "rating": "TV-MA"}, {"iso_3166_1": "GB", "rating": "18"}]}}
        """
        let wire = try JSONDecoder.tmdb.decode(TMDBWire.TVDetail.self, from: Data(json.utf8))
        #expect(wire.toDetail(region: nil).certifications == ["US": "TV-MA", "GB": "18"])
    }
}
