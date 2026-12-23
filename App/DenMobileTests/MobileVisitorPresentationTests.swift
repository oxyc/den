@testable import Den
import DenKit
import Foundation
import Testing

@MainActor
@Suite("Mobile Visitor presentation")
struct MobileVisitorPresentationTests {
    @Test("Visitor privacy and cleanup recovery copy is complete in every supported locale")
    func localizedVisitorCopy() {
        let expected: [String: [String]] = [
            "en": [
                "Visitor",
                "Private on this device · Erased when you switch",
                "Den couldn’t erase this visit. Visitor is still active; unlock this device and try again.",
            ],
            "es": [
                "Visitante",
                "Privado en este dispositivo · Se borra al cambiar",
                "Den no pudo borrar esta visita. El modo Visitante sigue activo; desbloquea este dispositivo e inténtalo de nuevo.",
            ],
            "sv": [
                "Besökare",
                "Privat på den här enheten · Raderas när du byter",
                "Den kunde inte radera besöket. Besökare är fortfarande aktivt; lås upp enheten och försök igen.",
            ],
        ]
        let keys = [
            "Visitor",
            "Private on this device · Erased when you switch",
            "Den couldn’t erase this visit. Visitor is still active; unlock this device and try again.",
        ]
        for (language, values) in expected {
            let locale = Locale(identifier: language)
            #expect(zip(keys, values).allSatisfy { key, value in
                MobileLocalization.string(key, locale: locale) == value
            })
        }
    }

    @Test("Visitor retirement removes only the exact visit presentation snapshots")
    func exactPresentationRetirement() async throws {
        let suite = "mobile-visitor-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appending(path: "visitor-shelves-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let namespace = "00112233445566778899aabbccddeeff"
        let visitor = UUID(uuidString: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")!
        let authority = "household:\(namespace):profile:aaaaaaaabbbb4ccc8dddeeeeeeeeeeee:visitor"
        let otherAuthority = "household:\(namespace):profile:11112222333344445555666677778888:kid"
        let profile = "mobile:\(authority)"
        let shelf = SavedShelfStore(
            profile: profile, policy: "policy", currentPolicy: { "policy" }, directory: directory
        )
        await shelf.save([], heroShelfID: nil)
        let item = MediaItem(
            identifier: MediaIdentifier(529, .movie), title: "Visitor", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        MobileBillboardRetention.keep([item], authority: authority, defaults: defaults)
        MobileBillboardRetention.keep([item], authority: otherAuthority, defaults: defaults)
        MobileAtlasTaxonomyRetention.keep(
            subgenres: ["quiet"], moods: [], authority: authority, policy: "policy", defaults: defaults
        )
        MobileHomeDiscoveryPolicyRetention.keep(
            "visitor-policy", authority: authority, metadataPolicy: "metadata", defaults: defaults
        )

        try MobileVisitorPresentationStorage.retire(
            namespaceID: namespace, visitorID: visitor, defaults: defaults, shelfDirectory: directory
        )

        #expect((try? FileManager.default.contentsOfDirectory(atPath: directory.path))?.isEmpty != false)
        #expect(MobileBillboardRetention.opening(authority: authority, defaults: defaults).isEmpty)
        #expect(MobileAtlasTaxonomyRetention.opening(
            authority: authority, policy: "policy", defaults: defaults
        ).subgenres.isEmpty)
        #expect(MobileHomeDiscoveryPolicyRetention.opening(
            authority: authority, metadataPolicy: "metadata", defaults: defaults
        ) == nil)
        #expect(MobileBillboardRetention.opening(authority: otherAuthority, defaults: defaults).count == 1)
    }

    @Test("Visitor retirement propagates an unreadable shelf directory")
    func shelfEnumerationFailure() throws {
        let suite = "mobile-visitor-enumeration-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let notDirectory = FileManager.default.temporaryDirectory.appending(path: "visitor-shelf-file-\(UUID())")
        try Data("not a directory".utf8).write(to: notDirectory)
        defer { try? FileManager.default.removeItem(at: notDirectory) }
        let namespace = "00112233445566778899aabbccddeeff"
        let visitor = UUID(uuidString: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")!
        let authority = "household:\(namespace):profile:aaaaaaaabbbb4ccc8dddeeeeeeeeeeee:visitor"
        let item = MediaItem(
            identifier: MediaIdentifier(529, .movie), title: "Visitor", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        MobileBillboardRetention.keep([item], authority: authority, defaults: defaults)

        #expect(throws: (any Error).self) {
            try MobileVisitorPresentationStorage.retire(
                namespaceID: namespace, visitorID: visitor, defaults: defaults, shelfDirectory: notDirectory
            )
        }
        #expect(MobileBillboardRetention.opening(authority: authority, defaults: defaults).count == 1)
    }

    @Test("an absent Visitor shelf directory is already retired")
    func absentShelfDirectory() throws {
        let missing = FileManager.default.temporaryDirectory.appending(path: "missing-visitor-shelves-\(UUID())")
        try SavedShelfStore.remove(profile: "mobile:visitor", directory: missing)
    }
}
