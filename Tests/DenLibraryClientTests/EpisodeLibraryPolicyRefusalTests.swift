@testable import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

@Suite("Episode library policy refusal")
struct EpisodeLibraryPolicyRefusalTests {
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

    @Test("a refused Continue answer is not cached as an absent mobile row")
    func refusedContinueRetries() async throws {
        let id = MediaIdentifier(1_393, .tv)
        let item = MediaItem(identifier: id, title: "The Office", overview: "", posterPath: nil,
                             backdropPath: nil, voteAverage: 8, releaseDate: nil)
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: "0000000000000001")
        _ = try await model.record(series: item, season: 1, episode: 2, progress: 0.4,
                                   at: Date(timeIntervalSince1970: 100))
        let probe = Probe()
        await SyncCoreTesting.$refusal.withValue(probe.failFirstContinue) {
            #expect(await model.continueEntry(for: id, library: []) == nil)
            #expect(await model.continueEntry(for: id, library: []) != nil)
            #expect(await model.continueEntry(for: id, library: []) != nil)
        }
        #expect(probe.count == 2, "one refusal, one recovery, then the successful answer is memoized")
    }
}
