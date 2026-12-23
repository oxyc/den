@testable import DenKit
import Testing

@Suite("Subtitle preference contract")
struct SubtitlePreferenceContractTests {
    @Test("absent, stale Off, explicit Off, and language match shared vectors")
    func readsThreeStates() throws {
        #expect(try SubtitlePreferenceContract.read([:]) == .automatic)
        #expect(try SubtitlePreferenceContract.read([
            SubtitlePreferenceContract.preferredLanguageKey: nil,
        ]) == .off)
        #expect(try SubtitlePreferenceContract.read([
            SubtitlePreferenceContract.preferredLanguageKey: nil,
            SubtitlePreferenceContract.explicitPreferenceKey: .bool(true),
        ]) == .off)
        #expect(try SubtitlePreferenceContract.read([
            SubtitlePreferenceContract.preferredLanguageKey: .string("sv"),
            SubtitlePreferenceContract.explicitPreferenceKey: .bool(true),
        ]) == .language("sv"))
    }

    @Test("every write returns the complete atomic pair")
    func writesAtomicPair() throws {
        let automatic = try SubtitlePreferenceContract.changes(for: .automatic)
        #expect(automatic[SubtitlePreferenceContract.preferredLanguageKey] == .some(nil))
        #expect(automatic[SubtitlePreferenceContract.explicitPreferenceKey] == .some(nil))

        let off = try SubtitlePreferenceContract.changes(for: .off)
        #expect(off[SubtitlePreferenceContract.preferredLanguageKey] == .some(nil))
        #expect(off[SubtitlePreferenceContract.explicitPreferenceKey] == .bool(true))

        let language = try SubtitlePreferenceContract.changes(for: .language("fi"))
        #expect(language[SubtitlePreferenceContract.preferredLanguageKey] == .string("fi"))
        #expect(language[SubtitlePreferenceContract.explicitPreferenceKey] == .bool(true))
    }

    @Test("malformed and partial explicit markers fail closed")
    func rejectsMalformedPairs() {
        #expect(throws: (any Error).self) {
            try SubtitlePreferenceContract.read([
                SubtitlePreferenceContract.explicitPreferenceKey: .bool(false),
            ])
        }
        #expect(throws: (any Error).self) {
            try SubtitlePreferenceContract.changes(for: .language("eng"))
        }
    }
}
