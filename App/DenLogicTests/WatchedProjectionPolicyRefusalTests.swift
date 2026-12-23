@testable import Den
@testable import DenKit
import DenLibraryClient
import Foundation
import Testing

@MainActor
@Suite("Watched projection policy refusal")
struct WatchedProjectionPolicyRefusalTests {
    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0

        func failFirstContinue(_ request: [String: JSONValue]) throws {
            guard request["op"] == .string("continue_entry") else { return }
            lock.lock()
            calls += 1
            let shouldFail = calls == 1
            lock.unlock()
            if shouldFail { throw SyncCore.Failure.rejected("injected") }
        }

        var count: Int { lock.withLock { calls } }
    }

    @Test("a refused Continue answer is retried on the next identical projection")
    func refusedContinueRetries() async throws {
        let id = MediaIdentifier(990_100, .tv)
        let store = EpisodeProgressStore(defaults: try #require(
            UserDefaults(suiteName: "den.test.\(UUID().uuidString)")
        ))
        store.record(series: id, season: 1, episode: 1, fraction: 0.4,
                     seriesItem: MediaItem(identifier: id, title: "Retry", overview: "", posterPath: nil,
                                           backdropPath: nil, voteAverage: 0, releaseDate: nil),
                     timeSeconds: 600, syncsSoon: false)
        let library = LibraryModel(store: InMemoryLibraryStore())
        await library.refresh()
        let projector = WatchedProjector()
        let probe = Probe()

        await SyncCoreTesting.$refusal.withValue(probe.failFirstContinue) {
            let refused = await projector.update(.init(episodes: store, library: library, sequence: 1))
            #expect(refused?.continuing.isEmpty == true)
            let recovered = await projector.update(.init(episodes: store, library: library, sequence: 2))
            #expect(recovered?.continuing.map(\.id) == [id])
            _ = await projector.update(.init(episodes: store, library: library, sequence: 3))
        }
        #expect(probe.count == 2, "one refusal, one recovery, then the successful answer is quiet")
    }
}
