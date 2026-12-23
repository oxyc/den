import Foundation
import Testing
@testable import DenKit

@Suite("Library device identity")
struct LibraryDeviceIdentityTests {
    private func defaults() -> UserDefaults {
        UserDefaults(suiteName: "library-device-id-\(UUID())")!
    }

    @Test("creates one valid stamp id and keeps it across callers")
    func createsStableIdentity() {
        let store = defaults()
        let first = LibraryDeviceIdentity.resolve(in: store)
        let second = LibraryDeviceIdentity.resolve(in: store)

        #expect(Pairing.isStampDeviceID(first))
        #expect(second == first)
        #expect(store.string(forKey: LibraryDeviceIdentity.defaultsKey) == first)
    }

    @Test("preserves a valid persisted identity")
    func preservesValidIdentity() {
        let store = defaults()
        let persisted = "0011223344556677"
        store.set(persisted, forKey: LibraryDeviceIdentity.defaultsKey)

        #expect(LibraryDeviceIdentity.resolve(in: store) == persisted)
        #expect(LibraryDeviceIdentity.existing(in: store) == persisted)
    }

    @Test(arguments: ["legacy-device", "550e8400-e29b-41d4-a716-446655440000"])
    func migratesMalformedLegacyIdentity(_ legacy: String) {
        let store = defaults()
        store.set(legacy, forKey: LibraryDeviceIdentity.defaultsKey)

        let resolved = LibraryDeviceIdentity.resolve(in: store)
        #expect(Pairing.isStampDeviceID(resolved))
        #expect(resolved != legacy)
        #expect(LibraryDeviceIdentity.resolution(in: store).aliases == [legacy])
        #expect(Set((0..<5).map { _ in LibraryDeviceIdentity.resolve(in: store) }) == [resolved])
    }

    @Test("a dotted legacy value cannot become an ambiguous directory alias")
    func rejectsDottedLegacyIdentity() {
        let store = defaults()
        store.set("legacy.device", forKey: LibraryDeviceIdentity.defaultsKey)

        let resolved = LibraryDeviceIdentity.resolution(in: store)
        #expect(Pairing.isStampDeviceID(resolved.id))
        #expect(resolved.aliases.isEmpty)
    }

    @Test("absorbs a profile-scoped legacy id without changing the installation id")
    func absorbsProfileLegacyIdentity() {
        let installation = defaults()
        let profile = defaults()
        installation.set("0011223344556677", forKey: LibraryDeviceIdentity.defaultsKey)
        let legacy = "550e8400-e29b-41d4-a716-446655440000"
        profile.set(legacy, forKey: LibraryDeviceIdentity.defaultsKey)

        let resolved = LibraryDeviceIdentity.absorbLegacyIdentity(from: profile, into: installation)

        #expect(resolved.id == "0011223344556677")
        #expect(resolved.aliases == [legacy])
        #expect(profile.object(forKey: LibraryDeviceIdentity.defaultsKey) == nil)
        #expect(LibraryDeviceIdentity.resolution(in: installation) == resolved)
    }

    @Test("concurrent first callers all receive one identity")
    func serializesFirstResolution() async {
        let suite = "library-device-id-concurrent-\(UUID())"
        let identities = await withTaskGroup(of: String.self, returning: [String].self) { group in
            for _ in 0..<64 {
                group.addTask {
                    LibraryDeviceIdentity.resolve(in: UserDefaults(suiteName: suite)!)
                }
            }
            var values: [String] = []
            for await value in group { values.append(value) }
            return values
        }

        #expect(Set(identities).count == 1)
        #expect(identities.first == LibraryDeviceIdentity.existing(in: UserDefaults(suiteName: suite)!))
    }
}
