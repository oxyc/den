import DenKit
import Testing

@Suite("Interface language contract")
struct InterfaceLanguageContractTests {
    @Test func readsPresenceAndSupportedValues() throws {
        let inherited = try InterfaceLanguageContract.read([:])
        #expect(inherited == .init(
            language: .english, explicit: false, supported: true, storedLanguage: nil
        ))
        let swedish = try InterfaceLanguageContract.read([
            InterfaceLanguageContract.key: .string("sv"),
        ])
        #expect(swedish == .init(
            language: .swedish, explicit: true, supported: true, storedLanguage: nil
        ))
        let heldEnglish = try InterfaceLanguageContract.read([
            InterfaceLanguageContract.key: nil,
        ])
        #expect(heldEnglish == .init(
            language: .english, explicit: true, supported: true, storedLanguage: nil
        ))
    }

    @Test func writesOnlyExplicitSupportedStrings() throws {
        #expect(try InterfaceLanguageContract.changes(for: .english)[InterfaceLanguageContract.key]
            == .some(.string("en")))
        #expect(try InterfaceLanguageContract.changes(for: .spanish)[InterfaceLanguageContract.key]
            == .some(.string("es")))
        #expect(try InterfaceLanguageContract.changes(for: .swedish)[InterfaceLanguageContract.key]
            == .some(.string("sv")))
    }

    @Test func mapsLocalesWithoutSplittingEnglishCache() {
        #expect(InterfaceLanguage.english.tmdbLanguage == nil)
        #expect(InterfaceLanguage.spanish.tmdbLanguage == "es-ES")
        #expect(InterfaceLanguage.swedish.tmdbLanguage == "sv-SE")
    }
}
