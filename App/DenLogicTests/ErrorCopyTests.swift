import DenKit
import Foundation
import Testing
@testable import Den

/// UX-08 — proves network errors map to distinct, specific copy (not one generic "something
/// went wrong").
@Suite("Error copy (UX-08)")
struct ErrorCopyTests {
    @Test("offline / timeout / connection-lost / generic are all distinct (AC1)")
    func test_errorCopy_distinguishesNetwork() {
        let offline = DenErrorCopy.message(for: URLError(.notConnectedToInternet))
        let timeout = DenErrorCopy.message(for: URLError(.timedOut))
        let lost = DenErrorCopy.message(for: URLError(.networkConnectionLost))
        let generic = DenErrorCopy.message(for: NSError(domain: "x", code: 1))
        #expect(offline.lowercased().contains("offline"))
        #expect(timeout.lowercased().contains("timed out"))
        #expect(Set([offline, timeout, lost, generic]).count == 4)
    }

    @Test("TMDB proxy rate limiting is named to the viewer")
    func test_errorCopy_namesTMDBRateLimit() {
        let copy = DenErrorCopy.message(for: TMDBError.rateLimited(retryAfter: 30))
        #expect(copy.lowercased().contains("rate-limiting"))
        #expect(copy.lowercased().contains("try again"))
    }
}
