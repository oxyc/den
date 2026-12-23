@testable import Den
@testable import DenKit
import DenLibraryClient
import Foundation
import Synchronization
import Testing

@Suite("Mobile durable Hearth downloads", .serialized)
@MainActor
struct MobileDurableDownloadsTests {
    private let hearthManifest = URL(string: "https://hearth.example/den/configured/manifest.json")!

    @Test("cancelled or failed movie jobs do not disable mobile Download, while active and completed jobs do")
    func cancelledMovieDownloadRemainsStartable() throws {
        let movie = MediaIdentifier(550, .movie)
        let snapshot = try JSONDecoder().decode(HearthJobsClient.Snapshot.self, from: Data(Self.movieStatesSnapshot.utf8))
        let byRef = Dictionary(uniqueKeysWithValues: snapshot.downloads.map { ($0.referenceId, $0) })

        #expect(MobileDetailView.blocksMovieDownload(try #require(byRef["ref-cancelled"]), for: movie) == false)
        #expect(MobileDetailView.blocksMovieDownload(try #require(byRef["ref-failed"]), for: movie) == false)
        #expect(MobileDetailView.blocksMovieDownload(try #require(byRef["ref-active"]), for: movie) == true)
        #expect(MobileDetailView.blocksMovieDownload(try #require(byRef["ref-done"]), for: movie) == true)
    }

    @Test("transient Hearth outage never falls back to the legacy download coordinator")
    func unavailableHearthNeverFallsBackToLegacy() async throws {
        let resolver = CountingSourceResolver()
        let fixture = try await MobileCommandFixture.open(
            kidSeries: true,
            addonManifest: hearthManifest,
            addonHTTP: FailingJobsHTTP(),
            playbackSources: resolver
        )
        defer { fixture.close() }
        let session = try #require(fixture.state.pairedLibrarySession)
        let library = try #require(session.library)
        let coordinator = MobileDownloadCoordinator()
        let series = MediaItem(
            identifier: MobileCommandFixture.seriesID, title: "Command Series", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 8, releaseDate: nil, genreIDs: []
        )

        await coordinator.begin(
            item: series, episode: EpisodeCoord(season: 1, episode: 1),
            state: fixture.state, library: library,
            context: MobileContentContext(state: fixture.state, library: library)
        )
        #expect(coordinator.phase == .failed("Downloads couldn’t be reached. Try again."))
        #expect(resolver.resolveCalls == 0)
        #expect(session.jobDownloads.isEmpty)

        await coordinator.beginSeason(
            item: series, season: 1, coordinates: [EpisodeCoord(season: 1, episode: 1)], watched: [],
            state: fixture.state, library: library,
            context: MobileContentContext(state: fixture.state, library: library)
        )
        #expect(coordinator.phase == .failed("Downloads couldn’t be reached. Try again."))
        #expect(resolver.resolveCalls == 0)
        #expect(session.jobDownloads.isEmpty)
    }

    private static let movieStatesSnapshot = #"""
    {
      "denJobs":{"version":1,"targetResolution":1,"minimumClientGeneration":1,"cutoverId":"cut_m","phase":"active"},
      "records":{
        "requests":[
          {"requestId":"r1","kind":"film","target":{"kind":"film","ref":"t1"},"status":"cancelled","requestedAt":1796120000000},
          {"requestId":"r2","kind":"film","target":{"kind":"film","ref":"t2"},"status":"active","requestedAt":1796121000000},
          {"requestId":"r3","kind":"film","target":{"kind":"film","ref":"t3"},"status":"active","requestedAt":1796122000000},
          {"requestId":"r4","kind":"film","target":{"kind":"film","ref":"t4"},"status":"completed","requestedAt":1796123000000}
        ],
        "references":[
          {"referenceId":"ref-cancelled","requestId":"r1","jobId":"j1","status":"cancelled"},
          {"referenceId":"ref-failed","requestId":"r2","jobId":"j2","status":"active"},
          {"referenceId":"ref-active","requestId":"r3","jobId":"j3","status":"active"},
          {"referenceId":"ref-done","requestId":"r4","jobId":"j4","status":"completed"}
        ],
        "jobs":[
          {
            "jobId":"j1","target":{"kind":"film","ref":"t1"},"state":"cancelled",
            "attempt":1,"actions":[],"createdAt":1796120000000,"updatedAt":1796120000000
          },
          {
            "jobId":"j2","target":{"kind":"film","ref":"t2"},"state":"failed",
            "attempt":1,"actions":["retry"],"createdAt":1796121000000,"updatedAt":1796121000000
          },
          {
            "jobId":"j3","target":{"kind":"film","ref":"t3"},"state":"active",
            "attempt":1,"actions":["cancel"],"createdAt":1796122000000,"updatedAt":1796122000000
          },
          {
            "jobId":"j4","target":{"kind":"film","ref":"t4"},"state":"completed",
            "attempt":1,"actions":[],"createdAt":1796123000000,"updatedAt":1796123000000
          }
        ]
      },
      "targets":[
        {
          "target":{"kind":"film","ref":"t1"},
          "content":{"namespace":"tmdb","type":"movie","id":"550"},
          "video":{"content":{"namespace":"tmdb","type":"movie","id":"550"},"id":"movie"},
          "name":"Film","displayLocale":"en-US"
        },
        {
          "target":{"kind":"film","ref":"t2"},
          "content":{"namespace":"tmdb","type":"movie","id":"550"},
          "video":{"content":{"namespace":"tmdb","type":"movie","id":"550"},"id":"movie"},
          "name":"Film","displayLocale":"en-US"
        },
        {
          "target":{"kind":"film","ref":"t3"},
          "content":{"namespace":"tmdb","type":"movie","id":"550"},
          "video":{"content":{"namespace":"tmdb","type":"movie","id":"550"},"id":"movie"},
          "name":"Film","displayLocale":"en-US"
        },
        {
          "target":{"kind":"film","ref":"t4"},
          "content":{"namespace":"tmdb","type":"movie","id":"550"},
          "video":{"content":{"namespace":"tmdb","type":"movie","id":"550"},"id":"movie"},
          "name":"Film","displayLocale":"en-US"
        }
      ]
    }
    """#
}

private final class FailingJobsHTTP: HTTPClient, Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw URLError(.cannotConnectToHost)
    }
}

private final class CountingSourceResolver: MobilePlaybackSourceResolving, Sendable {
    private let count = Mutex(0)
    var resolveCalls: Int { count.withLock { $0 } }

    func resolve(_ request: MobilePlaybackSourceRequest) async -> MobilePlaybackSourceResolution {
        count.withLock { $0 += 1 }
        return .unavailable("legacy should not run")
    }

    func prepare(choiceID: String, for request: MobilePlaybackSourceRequest) async -> MobilePlaybackPlanResolution {
        .unavailable("legacy should not run")
    }
}
