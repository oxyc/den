import Foundation
import Testing
@testable import DenKit

@Suite("Kid creation journal ownership")
struct KidProfileCreationJournalStoreTests {
    @Test("a new primary owner replaces only terminal recovery residue")
    func newOwnerClaimsRecoveryAfterOldTerminalDelete() throws {
        let household = "household"
        let secure = InMemorySecureStore([.kidProfileCreationRecovery: "old-terminal-residue"])
        let store = KidProfileCreationJournalStore(secure: secure, householdID: household)
        let journal = KidProfileCreationJournal(
            householdID: household,
            state: "journaled",
            authority: .object([
                "profile": .string(String(repeating: "a", count: 32)),
                "key": .string(Data(repeating: 0x42, count: 32).base64EncodedString()),
                "display": .object(["value": .object(["name": .string("Sam")])]),
                "maximumAge": .number(9),
            ]),
            candidate: nil, current: nil, directoryBase: nil, directoryGeneration: nil,
            candidateRetired: false
        )

        let owned = try store.start(journal)

        #expect(secure.read(.kidProfileCreationJournal) == .value(owned.raw))
        #expect(secure.read(.kidProfileCreationRecovery) == .value(owned.recoveryRaw))
        #expect(owned.raw != "old-terminal-residue")
    }

    @Test("explicit recovery discard removes both exact records")
    func explicitDiscardRemovesBothRecords() throws {
        let household = "household"
        let secure = InMemorySecureStore()
        let store = KidProfileCreationJournalStore(secure: secure, householdID: household)
        _ = try store.start(KidProfileCreationJournal(
            householdID: household, state: "journaled",
            authority: .object([
                "profile": .string(String(repeating: "b", count: 32)),
                "key": .string(Data(repeating: 0x43, count: 32).base64EncodedString()),
                "display": .object(["value": .object(["name": .string("Sam")])]),
                "maximumAge": .number(9),
            ]),
            candidate: nil, current: nil, directoryBase: nil, directoryGeneration: nil,
            candidateRetired: false
        ))

        try store.discardSavedAttempt()

        #expect(secure.read(.kidProfileCreationJournal) == .missing)
        #expect(secure.read(.kidProfileCreationRecovery) == .missing)
    }
}
