import Foundation
import Testing
@testable import DenKit

/// The provider ids a set of picks turns into for a `/discover` filter. The variant fold is the point: a pick is
/// only an id, and TMDB moves which tier is the primary one.
@Suite("Service provider ids")
struct ServiceProviderIDsTests {
    private func resolved(_ id: Int, country: String = "FI", variants: Set<Int> = []) -> ServiceDirectory.Resolved {
        ServiceDirectory.Resolved(
            pick: ServicePick(serviceID: id, country: country)!,
            service: WatchService(id: id, name: "Service \(id)", logoPath: nil, displayPriority: 0,
                                  mediaTypes: [.movie, .tv], variantIDs: variants))
    }

    @Test("a pick contributes its own id and every variant folded into it")
    func test_providerIDs_includesVariants() {
        #expect(resolved(119, variants: [9]).asArray.providerIDs == [119, 9])
    }

    /// Two services sharing a variant id must not send it twice — TMDB would take the repeat, but the query
    /// should be the same for the same picks.
    @Test("ids are de-duplicated, keeping first-seen order")
    func test_providerIDs_dedupes() {
        let picks = [resolved(8, variants: [1796]), resolved(1796, country: "US")]
        #expect(picks.providerIDs == [8, 1796])
    }

    @Test("the same service picked in two countries contributes its id once")
    func test_providerIDs_sameServiceTwoCountries() {
        #expect([resolved(8), resolved(8, country: "US")].providerIDs == [8])
    }

    /// No picks means no filter, which is what makes "scope this row" and "this household has no services" the
    /// same code path.
    @Test("no picks, no ids")
    func test_providerIDs_empty() {
        #expect([ServiceDirectory.Resolved]().providerIDs.isEmpty)
    }
}

private extension ServiceDirectory.Resolved {
    var asArray: [ServiceDirectory.Resolved] { [self] }
}
