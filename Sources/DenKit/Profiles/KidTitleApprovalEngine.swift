import CryptoKit
import Foundation

/// Writes an Owner approval of one title for one Kid: an `allow` entry in the household's
/// `kid-title-approvals:<kid>` document (profiles-v1 §5.1), validated by den-core and written with an exact-row
/// compare-and-swap, as Den Web writes it. Authorization is the caller's: the app checks the Owner PIN first. A
/// conflict or a lost response is read again, and a title already approved is left alone.
public actor KidTitleApprovalEngine {
    public enum Outcome: Sendable, Equatable {
        case changed
        case unchanged
    }

    public enum ApprovalError: Error, Equatable, Sendable {
        case noHousehold
        case noDirectory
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
        guard householdKey.count == 32 else { throw ApprovalError.noHousehold }
        self.http = http
        self.edgeURL = edgeURL
        household = LibraryWire.Keys(libraryKey: SymmetricKey(data: householdKey))
        self.now = now
    }

    public func approve(kid: ProfileDirectory.ProfileID, title: MediaIdentifier,
                        expectedHouseholdGeneration: String? = nil,
                        isAuthorized: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> Outcome {
        let name = KidTitleApprovals.logicalName(kid: kid.rawValue)
        let key = "\(title.mediaType.rawValue):\(title.id.rawValue)"
        for _ in 0..<5 {
            guard await isAuthorized() else { throw ApprovalError.superseded }
            try Task.checkCancellation()
            let observed = try await read(name: name, expectedGeneration: expectedHouseholdGeneration)
            guard await isAuthorized() else { throw ApprovalError.superseded }
            guard try ProfileDirectory.read(observed.directory).liveEntry(id: kid)?.role == .kid else {
                throw ApprovalError.notALiveKid
            }
            // A stored document den-core refuses approves nothing; it is replaced, keeping its row's sequence.
            let current = observed.approvals.flatMap {
                try? SyncCore.kidTitleApprovalsValidate(logicalName: name, document: $0,
                                                        directory: observed.directory)
            }
            var approvals = current?.object?["approvals"]?.object ?? [:]
            if approvals[key]?.object?["value"]?.string == "allow" { return .unchanged }
            approvals[key] = .object([
                "value": .string("allow"),
                "at": try SyncCore.value(stamp(after: Self.latestStamp(approvals))),
            ])
            var root = current?.object ?? [
                "format": .number(4), "kind": .string("kid-title-approvals"), "schema": .number(1),
                "kid": .string(kid.rawValue),
            ]
            root["approvals"] = .object(approvals)
            let next = try SyncCore.kidTitleApprovalsValidate(logicalName: name, document: .object(root),
                                                              directory: observed.directory)
            if try await cas(next, name: name, base: observed.base, generation: observed.generation,
                             isAuthorized: isAuthorized) {
                guard await isAuthorized() else { throw ApprovalError.superseded }
                return .changed
            }
        }
        throw ApprovalError.stalled
    }

    /// A stamp later than every approval in the document, whatever this clock says.
    private func stamp(after previous: Int64) -> WireStamp {
        let time = Swift.max(Int64((now().timeIntervalSince1970 * 1_000).rounded(.down)), previous + 1)
        return WireStamp(t: time, c: 0, d: String(household.id.prefix(16)))
    }

    private static func latestStamp(_ approvals: [String: JSONValue]) -> Int64 {
        approvals.values.compactMap { $0.object?["at"]?.array?.first?.number.map { Int64($0) } }.max() ?? 0
    }

    /// True when the write landed; a conflict or a lost response needs a fresh read before another write.
    private func cas(_ document: JSONValue, name: String, base: Int, generation: String,
                     isAuthorized: @escaping @MainActor @Sendable () -> Bool) async throws -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let sealed = try LibraryWire.seal(try encoder.encode(document), name: name, keys: household)
        guard await isAuthorized() else { throw ApprovalError.superseded }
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

    private struct Observed {
        let directory: JSONValue
        let approvals: JSONValue?
        /// The approval row's sequence, 0 when the Kid has none yet.
        let base: Int
        let generation: String
    }

    /// The whole household log, every page of one generation.
    private func allEntries() async throws -> (entries: [LibraryLogClient.Entry], generation: String) {
        var entries: [LibraryLogClient.Entry] = []
        var since = 0
        var generation = "0"
        var observedGeneration: String?
        while true {
            let page = try await client().changes(since: since, generation: generation)
            guard !page.missing else { throw ApprovalError.noDirectory }
            if let received = page.generation {
                guard observedGeneration == nil || observedGeneration == received else {
                    throw ApprovalError.invalidDirectory
                }
                observedGeneration = received
                generation = received
            }
            entries.append(contentsOf: page.entries)
            if !page.more { break }
            guard let last = page.entries.last else { throw ApprovalError.invalidDirectory }
            since = last.seq
        }
        guard let observedGeneration else { throw ApprovalError.invalidDirectory }
        return (entries, observedGeneration)
    }

    private func read(name: String, expectedGeneration: String?) async throws -> Observed {
        let (entries, observedGeneration) = try await allEntries()
        if let expectedGeneration, observedGeneration != expectedGeneration { throw ApprovalError.superseded }
        func newest(_ name: String) -> LibraryLogClient.Entry? {
            let key = LibraryWire.hex(LibraryWire.rowMac(name, keys: household))
            return entries.filter { $0.k == key }.max { $0.seq < $1.seq }
        }
        guard let profiles = newest("profiles") else { throw ApprovalError.noDirectory }
        guard case .profileDirectory(let directory) = LibraryWire.openEntry(k: profiles.k, v: profiles.v,
                                                                            keys: household) else {
            throw ApprovalError.invalidDirectory
        }
        let row = newest(name)
        var approvals: JSONValue?
        if let row, case .kidTitleApprovals(_, let document) = LibraryWire.openEntry(k: row.k, v: row.v,
                                                                                    keys: household) {
            approvals = document
        }
        return Observed(directory: directory.canonicalDocument, approvals: approvals, base: row?.seq ?? 0,
                        generation: observedGeneration)
    }

    private func client() -> LibraryLogClient {
        LibraryLogClient(http: http, baseURL: edgeURL, keys: household, wireVersion: 5)
    }
}
