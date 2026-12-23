import Foundation

/// A household that has been split into profiles (profiles-v1 §2, §8.2). Every profile reads it, so it holds only
/// household rows: activity — titles, seasons, deliveries, tracker state, a profile's preferences and keys — lives in
/// each profile's own library. den-core's `profile_household_write` decides what may be written to it, and its
/// `profile_household_audit` what it already holds that it should not; this extension applies both, as Den Web does.
extension LibraryLog {
    /// The wire minimum den-edge stamps on a household when its split into profiles commits.
    static let profileHouseholdWire = 5

    /// This log is a profile-aware household: den-edge answers it at wire minimum 5, or it holds a `profiles`
    /// directory. A profile library is neither.
    public var profileAwareHousehold: Bool {
        wireMinimum >= Self.profileHouseholdWire || profileDirectorySequence > 0
    }

    /// `row` as a profile-aware household takes it: whole, cut to its household values, or nil when it is refused.
    /// A row den-core cannot judge is refused: writing it would risk a profile's row in every profile's household.
    func householdScoped(_ row: WireRow, diagnostics: DenLog = .shared) -> WireRow? {
        do {
            let settings = row.settings
            let judged = settings?.name == "prefs" || settings?.name == "keys"
            switch try SyncCore.profileHouseholdWrite(name: row.name,
                                                      values: judged ? SyncCore.value(settings?.values) : nil) {
            case .allow:
                return row
            case .refuse:
                return nil
            case .restrict(let values):
                guard var restricted = settings else { return nil }
                restricted.values = restricted.values.filter { values[$0.key] != nil }
                return restricted.values.isEmpty ? nil : .settings(restricted)
            }
        } catch {
            diagnostics.error(.library, "library log: den-core could not judge a row for the household — not written")
            return nil
        }
    }

    /// Drop from `pending` every row of `chunk` a profile-aware household refuses, and cut the rest to their household
    /// half. A cut row that then says nothing new is dropped too, so `set:keys` is not rewritten on every sync.
    func withholdProfileRows(_ chunk: [String], from pending: inout [String: WireRow]) {
        guard profileAwareHousehold else { return }
        var withheld = 0
        for k in chunk {
            guard let row = pending[k] else { continue }
            guard let scoped = householdScoped(row) else {
                pending[k] = nil
                withheld += 1
                continue
            }
            pending[k] = scoped == known[k]?.row ? nil : scoped
        }
        reportWithheld(withheld)
    }

    /// Said when the count changes, not on every sync: a TV whose activity moved to a profile library stages its old
    /// local library on each pass and is refused the same rows each time.
    private func reportWithheld(_ count: Int) {
        guard count != lastWithheld else { return }
        lastWithheld = count
        guard count > 0 else { return }
        DenLog.shared.notice(.library, "library log: \(count) rows belong to a profile library and were not written "
            + "to the household")
    }

    /// What den-core's audit says the household holds that belongs to a profile, said when the count changes. This
    /// device never removes them: that is the household repair's, which an Owner runs after reviewing it.
    /// The audit reads the remembered rows alone, so rows unchanged since the last one are not sent to den-core again:
    /// every sync asked it about the whole household.
    func auditProfileHousehold(diagnostics: DenLog = .shared) {
        guard profileAwareHousehold, auditedKnownRevision != knownRevision else { return }
        auditedKnownRevision = knownRevision
        do {
            let rows = try known.values.map { seen -> JSONValue in
                guard let settings = seen.row.settings else { return .object(["name": .string(seen.row.name)]) }
                return .object(["name": .string(seen.row.name), "values": try SyncCore.value(settings.values)])
            }
            let audit = try SyncCore.profileHouseholdAudit(rows)
            let count = audit.remove.count + audit.rewrite.count
            guard count != lastAudited else { return }
            lastAudited = count
            guard count > 0 else { return }
            DenLog.shared.error(.library, "library log: the household holds \(audit.remove.count) profile rows and "
                + "\(audit.rewrite.count) settings rows with profile values — the household repair removes them")
        } catch {
            diagnostics.error(.library, "library log: den-core could not audit the household — no repair performed")
        }
    }
}
