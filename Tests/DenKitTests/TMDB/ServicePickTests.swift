import Foundation
import Testing
@testable import DenKit

/// SVC-2 — a pick is a service IN A COUNTRY, not a bare id.
///
/// The storage format and the migration are the two things that can lose a viewer's shelves, so they carry
/// most of the weight here.
@Suite("Service picks (SVC-2)")
struct ServicePickTests {

    @Test("Round-trips through its stored form")
    func roundTrip() throws {
        let pick = try #require(ServicePick(serviceID: 8, country: "FI"))
        #expect(pick.storageValue == "8@FI")
        #expect(ServicePick(storageValue: "8@FI") == pick)
    }

    /// The whole feature: the same provider in two countries is two picks, because atlas serves genuinely
    /// different catalogs for them.
    @Test("Same service, two countries, two distinct picks")
    func sameServiceDifferentCountries() throws {
        let fi = try #require(ServicePick(serviceID: 8, country: "FI"))
        let us = try #require(ServicePick(serviceID: 8, country: "US"))
        #expect(fi != us)
        #expect(Set([fi, us]).count == 2)
    }

    @Test("Country is normalised to uppercase, so 'fi' and 'FI' are one pick")
    func countryNormalised() throws {
        let lower = try #require(ServicePick(serviceID: 8, country: "fi"))
        #expect(lower.country == "FI")
        #expect(lower == ServicePick(serviceID: 8, country: " FI "))
        #expect(Set([lower, ServicePick(serviceID: 8, country: "Fi")!]).count == 1)
    }

    @Test("Refuses input that cannot name a shelf")
    func rejectsGarbage() {
        #expect(ServicePick(serviceID: 8, country: "") == nil)
        #expect(ServicePick(serviceID: 8, country: "FIN") == nil)   // not alpha-2
        #expect(ServicePick(serviceID: 8, country: "F1") == nil)    // not letters
        #expect(ServicePick(serviceID: 0, country: "FI") == nil)
        #expect(ServicePick(serviceID: -3, country: "FI") == nil)
        #expect(ServicePick(storageValue: "8") == nil)
        #expect(ServicePick(storageValue: "@FI") == nil)
        #expect(ServicePick(storageValue: "eight@FI") == nil)
        #expect(ServicePick(storageValue: "") == nil)
    }

    /// One corrupt entry must not cost the viewer every other pick they made.
    @Test("A bad entry is dropped, the rest survive")
    func parseSkipsBadEntries() {
        let picks = ServicePick.parse(["8@FI", "garbage", "15@US", "", "99@ZZZ"])
        #expect(picks.map(\.storageValue) == ["8@FI", "15@US"])
    }

    /// Defaults are mirrored to iCloud (SYNC-02); an unstable order would churn the mirror on every write.
    @Test("Encoding is sorted and de-duplicated for the iCloud mirror")
    func encodeIsStable() throws {
        let a = try #require(ServicePick(serviceID: 15, country: "US"))
        let b = try #require(ServicePick(serviceID: 8, country: "FI"))
        let c = try #require(ServicePick(serviceID: 8, country: "US"))
        #expect(ServicePick.encode([a, b, c, b]) == ["8@FI", "8@US", "15@US"])
        #expect(ServicePick.encode([c, a, b]) == ServicePick.encode([b, a, c]))
    }

    // MARK: - Migration (nobody loses a shelf on upgrade)

    @Test("Legacy bare ids are re-keyed to the region they were made in")
    func migratesLegacyIDs() {
        let migrated = ServicePick.migrating(legacyIDs: [8, 1899], region: "FI")
        #expect(ServicePick.encode(migrated) == ["8@FI", "1899@FI"])
    }

    @Test("Migration with no region produces nothing rather than an unservable pick")
    func migrationWithoutRegion() {
        // A pick with no country can't be served — the addon catalogs require one — so dropping it is
        // better than storing a shelf that can never load.
        #expect(ServicePick.migrating(legacyIDs: [8], region: "").isEmpty)
    }

    @Test("Migration is idempotent in effect — re-running yields the same set")
    func migrationIdempotent() {
        let once = ServicePick.migrating(legacyIDs: [8, 15], region: "FI")
        let twice = ServicePick.migrating(legacyIDs: [8, 15], region: "FI")
        #expect(ServicePick.encode(once) == ServicePick.encode(twice))
    }

    @Test("Sorts by country then id, so the stored array reads predictably")
    func sortOrder() throws {
        let picks = [
            try #require(ServicePick(serviceID: 15, country: "US")),
            try #require(ServicePick(serviceID: 8, country: "US")),
            try #require(ServicePick(serviceID: 76, country: "FI")),
        ].sorted()
        #expect(picks.map(\.storageValue) == ["76@FI", "8@US", "15@US"])
    }

    @Test("Codable round-trip matches the storage form")
    func codable() throws {
        let pick = try #require(ServicePick(serviceID: 8, country: "FI"))
        let restored = try JSONDecoder().decode(ServicePick.self, from: try JSONEncoder().encode(pick))
        #expect(restored == pick)
    }
}
