import Foundation

/// One chosen shelf: a service **in a country** (SVC-2).
///
/// The country is part of the identity, not a decoration. "Netflix Finland" and "Netflix US" are the same
/// provider id serving genuinely different catalogs — verified against den-atlas, which takes an explicit
/// `country=` and returns different titles for FI, US and SE. A pick keyed on the id alone cannot express
/// wanting both, and that is the whole point of picking a service from another country.
///
/// Stored as `"<id>@<CC>"` in a `stringArray`, because `UserPreferences` mirrors its keys to iCloud through a
/// small type map (SYNC-02) and a string array is one of the shapes it already carries. A struct would need a
/// new mirror type; a string does not.
public struct ServicePick: Hashable, Sendable, Codable, Identifiable, Comparable {
    public let serviceID: Int
    /// ISO-3166 alpha-2, uppercased. Never empty — a pick with no country cannot be served, since the addon
    /// catalogs require one.
    public let country: String

    public var id: String { storageValue }

    public init?(serviceID: Int, country: String) {
        let code = country.trimmingCharacters(in: .whitespaces).uppercased()
        guard serviceID > 0, code.count == 2, code.allSatisfy(\.isLetter) else { return nil }
        self.serviceID = serviceID
        self.country = code
    }

    // MARK: - Storage

    /// `"8@FI"`. Chosen over JSON so the stored value stays a `stringArray` and remains readable in
    /// `defaults read` — these get inspected by hand often enough for that to matter.
    public var storageValue: String { "\(serviceID)@\(country)" }

    public init?(storageValue: String) {
        let parts = storageValue.split(separator: "@", maxSplits: 1)
        guard parts.count == 2, let id = Int(parts[0]) else { return nil }
        self.init(serviceID: id, country: String(parts[1]))
    }

    /// Parse a stored array, dropping anything unreadable rather than failing the whole load — one corrupt
    /// entry must not cost the viewer every other pick they made.
    public static func parse(_ values: [String]) -> [ServicePick] {
        values.compactMap(ServicePick.init(storageValue:))
    }

    /// Sorted and de-duplicated, so what lands in defaults is order-stable for the iCloud mirror.
    public static func encode(_ picks: some Collection<ServicePick>) -> [String] {
        Set(picks).sorted().map(\.storageValue)
    }

    public static func < (a: ServicePick, b: ServicePick) -> Bool {
        (a.country, a.serviceID) < (b.country, b.serviceID)
    }

    // MARK: - Migration

    /// Pre-SVC-2 picks were bare service ids, implicitly meaning "in whatever region I am in". Re-key them to
    /// the region they were made in so an upgrade keeps every shelf the viewer had.
    public static func migrating(legacyIDs: some Collection<Int>, region: String) -> [ServicePick] {
        legacyIDs.compactMap { ServicePick(serviceID: $0, country: region) }
    }
}
