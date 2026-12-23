import Foundation
import Testing
@testable import DenKit

/// The TMDB lists the TV and the phone both offer atlas for a member's billboard (`BillboardCandidates`).
@Suite("Billboard candidates")
struct BillboardCandidatesTests {
    private struct Down: Error {}

    private func items(_ base: Int, _ type: MediaType = .movie) -> [MediaItem] {
        (0..<20).map {
            MediaItem(identifier: MediaIdentifier(base + $0, type), title: "T", overview: "", posterPath: nil,
                      backdropPath: nil, voteAverage: 7, releaseDate: nil)
        }
    }

    private var lists: BillboardCandidates.Lists {
        .init(trendingMovies: { self.items(100) }, trendingSeries: { self.items(200, .tv) },
              nowPlaying: { self.items(300) }, upcoming: { throw Down() }, onTheAir: { self.items(500, .tv) })
    }

    @Test("Home offers all five lists, trending as rankings; a failed list is offered empty")
    func home() async {
        let offered = await BillboardCandidates.offered(surface: .home, from: lists)
        #expect(offered.map(\.ranked) == [true, true, false, false, false])
        #expect(offered.map(\.items.count) == [20, 20, 20, 0, 20])
        let request = RecommendRequest(surface: .home, now: Date(), fresh: true, services: [ServicePick](),
                                       records: [], hide: .init(minYear: nil, genres: [], languages: [], anime: false),
                                       lists: offered)
        #expect(request.candidates.count == 80)
        #expect(request.candidates.first?.rank == 0)
        #expect(request.candidates.first?.of == 20)
        #expect(request.candidates.last?.rank == nil)
    }

    @Test("Movies and Series offer only their own type's lists")
    func surfaces() async {
        let movies = await BillboardCandidates.offered(surface: .movies, from: lists)
        #expect(movies.map(\.items.count) == [20, 0, 20, 0, 0])
        let series = await BillboardCandidates.offered(surface: .series, from: lists)
        #expect(series.map(\.items.count) == [0, 20, 0, 0, 20])
    }
}
