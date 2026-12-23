import CryptoKit
import Foundation

/// Changes a Kid's content policy in the household's `profiles` directory (profiles-v1 §5): den-core's stamped
/// `policy` operation, written with the same exact-row compare-and-swap that creates a Kid. Authorization is the
/// caller's: the app asks for the Owner PIN first. A conflict or a lost response is read again, and a policy the
/// directory already holds is left alone.
public actor KidProfilePolicyEngine {
    public enum Outcome: Sendable, Equatable {
        case changed
        case unchanged
    }

    public enum PolicyError: Error, Equatable, Sendable {
        case noHousehold
        case invalidInput
        case splitNotActive
        case invalidDirectory
        case notALiveKid
        case superseded
        case stalled
    }

    private let http: any HTTPClient
    private let edgeURL: URL
    private let household: LibraryWire.Keys
    private let now: @Sendable () -> Date

    public init(http: any HTTPClient, edgeURL: URL, householdKey: Data,
                now: @escaping @Sendable () -> Date = Date.init) throws {
        guard householdKey.count == 32 else { throw PolicyError.noHousehold }
        self.http = http
        self.edgeURL = edgeURL
        household = LibraryWire.Keys(libraryKey: SymmetricKey(data: householdKey))
        self.now = now
    }

    public func set(profile: ProfileDirectory.ProfileID, maximumAge: Int?,
                    unknownRatings: ProfileDirectory.UnknownRatings,
                    expectedHouseholdGeneration: String? = nil,
                    isAuthorized: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> Outcome {
        guard maximumAge.map({ (0...18).contains($0) }) ?? true else { throw PolicyError.invalidInput }
        for _ in 0..<5 {
            guard await isAuthorized() else { throw PolicyError.superseded }
            try Task.checkCancellation()
            let observed = try await readDirectory(expectedGeneration: expectedHouseholdGeneration)
            guard await isAuthorized() else { throw PolicyError.superseded }
            let directory = try ProfileDirectory.read(observed.directory)
            guard let entry = directory.liveEntry(id: profile), entry.role == .kid else {
                throw PolicyError.notALiveKid
            }
            if entry.policy == .init(maximumAge: maximumAge, unknownRatings: unknownRatings) {
                return .unchanged
            }
            let next = try SyncCore.profilesSetPolicy(
                observed.directory, profile: profile.rawValue, maximumAge: maximumAge,
                unknownRatings: unknownRatings, at: stamp(after: Self.policyStamp(observed.directory, profile)))
            if try await casDirectory(
                next, base: observed.base, generation: observed.generation, isAuthorized: isAuthorized
            ) {
                guard await isAuthorized() else { throw PolicyError.superseded }
                return .changed
            }
        }
        throw PolicyError.stalled
    }

    /// A stamp later than the policy it replaces, whatever this clock says.
    private func stamp(after previous: Int64) -> WireStamp {
        let time = Swift.max(Int64((now().timeIntervalSince1970 * 1_000).rounded(.down)), previous + 1)
        return WireStamp(t: time, c: 0, d: String(household.id.prefix(16)))
    }

    private static func policyStamp(_ directory: JSONValue, _ profile: ProfileDirectory.ProfileID) -> Int64 {
        let at = directory.object?["profiles"]?.object?[profile.rawValue]?.object?["policy"]?.object?["at"]
        return at?.array?.first?.number.map { Int64($0) } ?? 0
    }

    /// True when the write landed; a conflict or a lost response needs a fresh read before another write.
    private func casDirectory(
        _ directory: JSONValue,
        base: Int,
        generation: String,
        isAuthorized: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> Bool {
        let materialized = try SyncCore.profilesMaterialize(directory)
        guard materialized.directory == directory,
              let plaintext = LibraryWire.fromBase64url(materialized.plaintext) else {
            throw PolicyError.invalidDirectory
        }
        let sealed = try LibraryWire.seal(plaintext, name: "profiles", keys: household)
        guard await isAuthorized() else { throw PolicyError.superseded }
        try Task.checkCancellation()
        do {
            let answer = try await client().batch([.init(k: sealed.k, base: base, v: sealed.v)],
                                                  generation: generation)
            return answer.conflicts.isEmpty && answer.applied.count == 1
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as LibraryLogClient.LogError {
            if case .upgradeRequired = error { throw error }
            return false
        } catch {
            return false
        }
    }

    private struct DirectoryRead {
        let directory: JSONValue
        let base: Int
        let generation: String
    }

    private func readDirectory(expectedGeneration: String? = nil) async throws -> DirectoryRead {
        var entries: [LibraryLogClient.Entry] = []
        var since = 0
        var generation = "0"
        var observedGeneration: String?
        var wireMinimum: Int?
        while true {
            let page = try await client().changes(since: since, generation: generation)
            guard !page.missing else { throw PolicyError.splitNotActive }
            if let received = page.generation {
                guard observedGeneration == nil || observedGeneration == received else {
                    throw PolicyError.invalidDirectory
                }
                observedGeneration = received
                generation = received
            }
            wireMinimum = page.wireMinimum ?? wireMinimum
            entries.append(contentsOf: page.entries)
            if !page.more { break }
            guard let last = page.entries.last else { throw PolicyError.invalidDirectory }
            since = last.seq
        }
        guard wireMinimum == 5 else { throw PolicyError.splitNotActive }
        if let expectedGeneration, observedGeneration != expectedGeneration { throw PolicyError.superseded }
        let key = LibraryWire.hex(LibraryWire.rowMac("profiles", keys: household))
        guard let row = entries.filter({ $0.k == key }).max(by: { $0.seq < $1.seq }) else {
            throw PolicyError.splitNotActive
        }
        guard case .profileDirectory(let directory) = LibraryWire.openEntry(k: row.k, v: row.v, keys: household),
              let observedGeneration else { throw PolicyError.invalidDirectory }
        return DirectoryRead(directory: directory.canonicalDocument, base: row.seq, generation: observedGeneration)
    }

    private func client() -> LibraryLogClient {
        LibraryLogClient(http: http, baseURL: edgeURL, keys: household, wireVersion: 5)
    }
}

extension SyncCore {
    /// Set one profile's content policy through den-core's canonical stamped operation, which validates the result.
    static func profilesSetPolicy(_ document: JSONValue, profile: String, maximumAge: Int?,
                                  unknownRatings: ProfileDirectory.UnknownRatings, at: WireStamp) throws -> JSONValue {
        try call([
            "op": .string("profiles_apply"), "document": document, "operation": .string("policy"),
            "profile": .string(profile),
            "value": .object([
                "maximumAge": maximumAge.map { .number(Double($0)) } ?? .null,
                "unknownRatings": .string(unknownRatings.rawValue),
            ]),
            "at": try value(at),
        ])
    }
}
