@testable import Den
import DenKit
import DenLibraryClient
import Foundation
import Testing

/// The iPhone's whole-screen failure states keep the cause of the error, so the screen can say what to do.
@Suite("Mobile error causes")
@MainActor
struct MobileErrorCauseTests {
    private static let client = TMDBClient(httpClient: MobileProductionSmokeHTTP(), apiKey: "")

    @Test("a failed Home load publishes the cause, not a bare failure")
    func test_homeFailureCarriesCause() async {
        let cases: [(any Error, DenErrorCause)] = [
            (URLError(.notConnectedToInternet), .offline),
            (TMDBError.rateLimited(retryAfter: nil), .tmdbRateLimited),
            (TMDBError.unauthorized, .tmdbKeyRejected),
            (NSError(domain: "x", code: 1), .generic),
            (TMDBError.notFound, .discoveryUnavailable),
        ]
        for (error, expected) in cases {
            let model = MobileHomeModel()
            await model.load(client: Self.client, allowsDiscovery: true, fetch: { throw error })
            guard case .failed(let cause) = model.phase else {
                Issue.record("\(error) did not publish a failure")
                continue
            }
            #expect(cause == expected, "\(error)")
        }
    }

    @Test("a failed Search query reads a 404 as the discovery service failing, not a missing title")
    func test_searchFailureCarriesListCause() async {
        let model = MobileSearchModel()
        model.query = "missing"
        let failing = AsyncThrowingStream<[SearchItem], Error> { $0.finish(throwing: TMDBError.notFound) }
        await model.search(
            state: MobileAppState(testingLibrarySeed: []), access: .syncedLibraryOnly([]), snapshotOverride: failing
        )
        guard case .failed(let cause) = model.phase else {
            Issue.record("the search did not publish a failure")
            return
        }
        #expect(cause == .discoveryUnavailable)
    }

    @Test("a detail lane failure keeps the cause so the row can name it")
    func test_laneFailureCarriesCause() {
        let failure = MobileDetailLaneFailure(
            id: "tmdb-collection", cause: MobileDiscoveryFailure.describing(TMDBError.notFound).cause
        )
        #expect(failure.cause.message(locale: Locale(identifier: "es")) == "No se encontró ese título en TMDB.")
    }
}
