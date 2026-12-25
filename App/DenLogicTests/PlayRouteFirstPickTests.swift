import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("tvOS PlayRoute expectedRuntime and firstPick")
struct PlayRouteFirstPickTests {
    @Test("runtimeSeconds converts positive minutes and rejects nil or non-positive values")
    func runtimeSecondsConversion() {
        #expect(PlayRoute.runtimeSeconds(minutes: 58) == 3_480)
        #expect(PlayRoute.runtimeSeconds(minutes: 0) == nil)
        #expect(PlayRoute.runtimeSeconds(minutes: -10) == nil)
        #expect(PlayRoute.runtimeSeconds(minutes: nil) == nil)
    }

    @Test("seeding expectedRuntime before start lets firstPick skip an oversized source for a proven link rate")
    func expectedRuntimeBeforeStartFitsProvenRate() async throws {
        let oversized = try #require(URL(string: "https://x/2160p-10gb.mkv"))
        let fitting = try #require(URL(string: "https://x/1080p-3gb.mkv"))
        let route = PlayRoute(
            candidates: [oversized, fitting],
            expectedRuntime: PlayRoute.runtimeSeconds(minutes: 58)
        )
        let stub = StubBackend(kind: .universal)
        let model = PlayerModel(
            candidates: route.candidates,
            sizes: [oversized: 10_459 * 1_024 * 1_024, fitting: 3_706 * 1_024 * 1_024],
            sourceReadiness: [oversized: .ready, fitting: .ready],
            makeBackend: { _ in stub }
        )
        model.playbackSession.storedRates = .init(ready: 11, prepared: nil)
        model.expectedRuntime = route.expectedRuntime

        await model.start()

        #expect(model.index == 1, "expectedRuntime seeded before start() must skip the ~25 Mbps release at 11 Mbps")
        #expect(stub.loadedURLs == [fitting])
        model.stop()
    }
}
