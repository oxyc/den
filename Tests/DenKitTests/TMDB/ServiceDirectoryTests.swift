import Foundation
import Testing
@testable import DenKit

/// SVC-2 — services picked from countries other than your own.
///
/// The bug this exists to prevent: `ServiceCatalog.resolve` drops ids the CURRENT region cannot account
/// for, so a cross-country pick was written to preferences and then silently vanished on the next launch.
/// Every test here is about a pick surviving something.
@Suite("Service directory across countries (SVC-2)")
struct ServiceDirectoryTests {
    private func svc(_ id: Int, _ name: String, priority: Int = 1,
                     variants: Set<Int> = []) -> WatchService {
        WatchService(id: id, name: name, logoPath: nil, displayPriority: priority,
                     mediaTypes: [.movie, .tv], variantIDs: variants)
    }

    private func pick(_ id: Int, _ country: String) -> ServicePick {
        ServicePick(serviceID: id, country: country)!
    }

    /// FI has Netflix + Viaplay + SkyShowtime; US has Netflix + Hulu. Netflix is in both.
    private var directory: ServiceDirectory {
        var d = ServiceDirectory()
        d.store(ServiceCatalog(region: "FI", services: [
            svc(8, "Netflix"), svc(76, "Viaplay", priority: 2), svc(1773, "SkyShowtime", priority: 3),
        ]))
        d.store(ServiceCatalog(region: "US", services: [
            svc(8, "Netflix"), svc(15, "Hulu", priority: 2),
        ]))
        return d
    }

    @Test("A pick from another country survives — the whole point of SVC-2")
    func resolvesAcrossCountries() {
        let resolved = directory.resolve([pick(8, "FI"), pick(15, "US")], home: "FI")
        #expect(resolved.map(\.service.name) == ["Netflix", "Hulu"])
        #expect(resolved.map(\.country) == ["FI", "US"])
    }

    /// THE feature: the same provider in two countries is two shelves, because atlas serves different
    /// catalogs for them. A resolve that deduped by service id could not express this.
    @Test("Netflix FI and Netflix US both resolve, as two entries")
    func sameServiceTwoCountries() {
        let resolved = directory.resolve([pick(8, "FI"), pick(8, "US")], home: "FI")
        #expect(resolved.count == 2)
        #expect(resolved.map(\.country) == ["FI", "US"])
        #expect(resolved.allSatisfy { $0.service.name == "Netflix" })
        #expect(Set(resolved.map(\.id)).count == 2)   // distinct identity for SwiftUI
    }

    /// The regression guard for the original bug: a single-country catalog cannot resolve a US pick.
    @Test("A single FI catalog alone still cannot resolve the US pick")
    func singleCatalogDropsForeignPick() {
        let fi = ServiceCatalog(region: "FI", services: [svc(8, "Netflix"), svc(76, "Viaplay")])
        #expect(fi.resolve([8, 15]).map(\.id) == [8])
        #expect(fi.unresolved([8, 15]) == [15])
    }

    @Test("Home country leads, and its market's ordering is kept")
    func homeFirst() {
        let resolved = directory.resolve([pick(15, "US"), pick(76, "FI"), pick(8, "FI")], home: "FI")
        #expect(resolved.map(\.service.name) == ["Netflix", "Viaplay", "Hulu"])
    }

    @Test("Switching home country reorders but keeps every pick")
    func switchingHomeKeepsPicks() {
        let picks = [pick(8, "FI"), pick(15, "US"), pick(76, "FI")]
        let fromFI = Set(directory.resolve(picks, home: "FI").map(\.id))
        let fromUS = Set(directory.resolve(picks, home: "US").map(\.id))
        #expect(fromFI == fromUS)
        #expect(fromFI.count == 3)
        #expect(directory.resolve(picks, home: "US").first?.service.name == "Hulu")
        #expect(directory.resolve(picks, home: "FI").first?.service.name == "Netflix")
    }

    @Test("A pick whose country carries no such service is reported, not dropped")
    func unresolvedIsReported() {
        // FI has no Hulu; the pick names FI, so it cannot resolve.
        #expect(directory.unresolved([pick(15, "FI")]) == [pick(15, "FI")])
        #expect(directory.unresolved([pick(15, "US")]).isEmpty)
    }

    @Test("A pick in a country with no loaded directory is reported, not dropped")
    func unloadedCountryReported() {
        #expect(directory.resolve([pick(8, "SE")], home: "FI").isEmpty)
        #expect(directory.unresolved([pick(8, "SE")]) == [pick(8, "SE")])
    }

    @Test("Removing a country makes its picks unresolved, not invisible")
    func removingACountrySurfacesItsPicks() {
        var d = directory
        d.remove(country: "US")
        #expect(d.resolve([pick(8, "FI"), pick(15, "US")], home: "FI").map(\.country) == ["FI"])
        #expect(d.unresolved([pick(15, "US")]) == [pick(15, "US")])
    }

    /// A saved pick is just an id, and which tier variant wins the fold can change between fetches
    /// (`WatchService.variantIDs` exists for exactly this).
    @Test("A pick saved as a tier variant still resolves")
    func variantPickResolves() {
        var d = ServiceDirectory()
        d.store(ServiceCatalog(region: "FI", services: [svc(8, "Netflix", variants: [1796])]))
        #expect(d.resolve([pick(1796, "FI")], home: "FI").map(\.service.id) == [8])
        #expect(d.unresolved([pick(1796, "FI")]).isEmpty)
    }

    @Test("countriesCarrying names where a service can be found")
    func countriesCarrying() {
        #expect(directory.countriesCarrying(8) == ["FI", "US"])
        #expect(directory.countriesCarrying(15) == ["US"])
        #expect(directory.countriesCarrying(999).isEmpty)
    }

    @Test("A catalog with no region is refused rather than filed under an empty key")
    func regionlessCatalogRejected() {
        var d = ServiceDirectory()
        d.store(ServiceCatalog(region: "", services: [svc(8, "Netflix")]))
        #expect(d.isEmpty)
        #expect(d.countries.isEmpty)
    }

    @Test("Storing the same country twice replaces rather than accumulates")
    func storeReplaces() {
        var d = ServiceDirectory()
        d.store(ServiceCatalog(region: "FI", services: [svc(8, "Netflix")]))
        d.store(ServiceCatalog(region: "FI", services: [svc(76, "Viaplay")]))
        #expect(d.countries == ["FI"])
        #expect(d.resolve([pick(8, "FI"), pick(76, "FI")], home: "FI").map(\.service.id) == [76])
    }

    @Test("Round-trips through its stored form — picks must survive a relaunch")
    func codableRoundTrip() throws {
        let restored = try JSONDecoder().decode(
            ServiceDirectory.self, from: try JSONEncoder().encode(directory))
        #expect(restored == directory)
        #expect(restored.resolve([pick(15, "US")], home: "FI").first?.service.name == "Hulu")
    }

    @Test("An empty directory resolves to nothing without crashing")
    func emptyDirectory() {
        #expect(ServiceDirectory.empty.resolve([pick(8, "FI")], home: "FI").isEmpty)
        #expect(ServiceDirectory.empty.unresolved([pick(8, "FI")]) == [pick(8, "FI")])
    }
}
