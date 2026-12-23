import Foundation

/// One Kid's title-approval document as the household log last delivered it (profiles-v1 §5.1).
struct KidApprovalRecord: Equatable {
    var seq: Int
    var document: JSONValue
}

/// A page's newest version of one Kid's approval document, with the sealed bytes the state table keeps.
struct KidApprovalUpdate {
    var seq: Int
    var v: String
    var document: JSONValue
}

/// The titles an Owner approved for one Kid: `allow` entries of a `kid-title-approvals:<kid>` document that den-core
/// validates against the live directory. A live `allow` lifts `maximumAge` and `unknownRatings` for that title and
/// that Kid only; it is not evidence about the title's `minimumAge`, and a tombstone retains the key but approves
/// nothing.
public struct KidTitleApprovals: Sendable, Equatable {
    public let kid: String
    public let allowed: Set<MediaIdentifier>

    public static func logicalName(kid: String) -> String { "kid-title-approvals:\(kid)" }

    /// Validate `document` in its logical-name and directory context (den-core `kid_title_approvals_validate`) and
    /// read its effective `allow` entries. A document den-core refuses approves nothing.
    public static func read(_ document: JSONValue, directory: ProfileDirectory) throws -> Self {
        guard let kid = document.object?["kid"]?.string else { throw SyncCore.Failure.protocolMismatch }
        _ = try SyncCore.kidTitleApprovalsValidate(logicalName: logicalName(kid: kid), document: document,
                                                   directory: directory.canonicalDocument)
        var allowed = Set<MediaIdentifier>()
        for (key, entry) in document.object?["approvals"]?.object ?? [:] {
            guard entry.object?["value"]?.string == "allow", let title = identifier(key) else { continue }
            allowed.insert(title)
        }
        return Self(kid: kid, allowed: allowed)
    }

    /// `movie:<id>` or `tv:<id>` with a canonical positive uint32 id.
    static func identifier(_ key: String) -> MediaIdentifier? {
        let parts = key.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let id = UInt32(parts[1]), id > 0, String(id) == parts[1] else { return nil }
        switch parts[0] {
        case "movie": return MediaIdentifier(Int(id), .movie)
        case "tv": return MediaIdentifier(Int(id), .tv)
        default: return nil
        }
    }
}

extension SyncCore {
    /// Validate one per-Kid title-approval document in its logical-name and directory context (profiles-v1 §5.1).
    static func kidTitleApprovalsValidate(logicalName: String, document: JSONValue,
                                          directory: JSONValue) throws -> JSONValue {
        try call(["op": .string("kid_title_approvals_validate"), "logicalName": .string(logicalName),
                  "document": document, "directory": directory])
    }
}

extension LibraryLog {
    /// What this log may say about a Kid's approvals: nothing unless the household directory is valid, the Kid is live
    /// in it, and den-core accepts the document. Failures are logged, never read as an approval.
    public func approvedTitles(forKid kid: String, diagnostics: DenLog = .shared) -> Set<MediaIdentifier> {
        guard let record = kidApprovals[kid] else { return [] }
        guard case .valid(let directory) = profileDirectoryState, directory.liveEntry(id: .init(rawValue: kid))?.role == .kid
        else { return [] }
        do {
            return try KidTitleApprovals.read(record.document, directory: directory).allowed
        } catch {
            diagnostics.error(.library, "kid title approvals: validation_refused; none apply")
            return []
        }
    }

    /// Keep the newest approval document of each Kid in the state table, beside the directory.
    func rememberApprovals(_ updates: [String: KidApprovalUpdate]) throws {
        for (kid, update) in updates where update.seq > (kidApprovals[kid]?.seq ?? 0) {
            let sealed = SealedKnown(seq: update.seq, v: update.v)
            try table.apply(put: [(key: Self.approvalsPrefix + kid, value: try JSONEncoder().encode(sealed))])
            kidApprovals[kid] = KidApprovalRecord(seq: update.seq, document: update.document)
        }
    }

    static func restoreApprovals(key: String, value: Data, keys: LibraryWire.Keys) -> KidApprovalRecord? {
        let kid = String(key.dropFirst(approvalsPrefix.count))
        guard let sealed = try? JSONDecoder().decode(SealedKnown.self, from: value) else { return nil }
        let k = LibraryWire.hex(LibraryWire.rowMac(KidTitleApprovals.logicalName(kid: kid), keys: keys))
        guard case .kidTitleApprovals(let named, let document) = LibraryWire.openEntry(k: k, v: sealed.v, keys: keys),
              named == kid else { return nil }
        return KidApprovalRecord(seq: sealed.seq, document: document)
    }
}
