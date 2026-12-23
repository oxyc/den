import Foundation
import Testing
@testable import DenKit

/// The poster card's score is one decision for Apple TV and the iPhone: both call `RatingSource.cardScore`.
@Suite("Poster card score")
struct CardScoreTests {
    private func item(vote: Double, source: RatingSource = .tmdb) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(1, .movie), title: "Film", overview: "", posterPath: nil,
                  backdropPath: nil, voteAverage: vote, releaseDate: nil, ratingSource: source)
    }

    @Test("the card's own score shows while its source is enabled")
    func ownScore() {
        let score = RatingSource.cardScore(item: item(vote: 7.4), enabled: Set(RatingSource.allCases), cachedIMDb: nil)
        #expect(score == RatingSource.CardScore(source: .tmdb, value: 7.4))
    }

    @Test("TMDB ratings switched off leave no badge")
    func tmdbOff() {
        let enabled: Set<RatingSource> = [.imdb, .rottenTomatoes]
        #expect(RatingSource.cardScore(item: item(vote: 7.4), enabled: enabled, cachedIMDb: nil) == nil)
        #expect(RatingSource.cardScore(item: item(vote: 7.4), enabled: [], cachedIMDb: 8.1) == nil)
    }

    @Test("a cached IMDb score wins when IMDb is enabled, and is ignored when it is not")
    func cachedIMDb() {
        let film = item(vote: 7.4)
        #expect(RatingSource.cardScore(item: film, enabled: [.imdb, .tmdb], cachedIMDb: 8.1)
            == RatingSource.CardScore(source: .imdb, value: 8.1))
        #expect(RatingSource.cardScore(item: film, enabled: [.tmdb], cachedIMDb: 8.1)
            == RatingSource.CardScore(source: .tmdb, value: 7.4))
    }

    @Test("an item scored by IMDb needs IMDb enabled, and an unrated one shows nothing")
    func catalogSource() {
        let imdbScored = item(vote: 7.9, source: .imdb)
        #expect(RatingSource.cardScore(item: imdbScored, enabled: [.imdb], cachedIMDb: nil)
            == RatingSource.CardScore(source: .imdb, value: 7.9))
        #expect(RatingSource.cardScore(item: imdbScored, enabled: [.tmdb], cachedIMDb: nil) == nil)
        #expect(RatingSource.cardScore(item: item(vote: 0), enabled: Set(RatingSource.allCases), cachedIMDb: nil) == nil)
    }
}
