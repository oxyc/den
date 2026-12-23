import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("Protected library device cache")
struct LibraryDevicesProtectedCacheTests {
    private static let tvID = "aaaaaaaaaaaaaaaa"

    private func defaults() -> UserDefaults {
        let defaults = UserDefaults(suiteName: "library-devices-protected-\(UUID())")!
        defaults.set(Self.tvID, forKey: LibraryDevices.deviceIDKey)
        return defaults
    }

    @Test("legacy device credentials leave defaults without losing this launch's synced directory")
    func sensitiveDefaultsMigration() throws {
        let defaults = defaults()
        let secure = InMemorySecureStore()
        let remote = "8899aabbccddeeff"
        let removed = "0011223344556677"
        let localPlay = Pairing.newPlayKey()
        let remotePlay = Pairing.newPlayKey()
        let pending = "https://addons.example/secret-token/manifest.json"
        let futureSecret = "future-credential-value"
        let legacy: [String: ConfigValue] = [
            "\(Self.tvID).play": .string(localPlay),
            "\(remote).name": .string("Bedroom TV"),
            "\(remote).kind": .string("tv"),
            "\(remote).play": .string(remotePlay),
            "\(remote).pending": .stringArray([pending]),
            "\(remote).futureCredential": .string(futureSecret),
        ]
        defaults.set(try JSONEncoder().encode(legacy), forKey: LibraryDevices.entriesKey)
        defaults.set(["\(removed).pending", "\(removed).play"], forKey: LibraryDevices.removedKey)
        defaults.set("lib-one", forKey: LibraryDevices.playKeyLibraryKey)

        let devices = LibraryDevices(defaults: defaults, libraryID: { "lib-one" }, secure: secure)
        let live = devices.settings()
        #expect(live["\(Self.tvID).play"] == .some(.string(localPlay)))
        #expect(live["\(remote).play"] == .some(.string(remotePlay)))
        #expect(live["\(remote).pending"] == .some(.stringArray([pending])))
        #expect(live["\(remote).futureCredential"] == .some(.string(futureSecret)),
                "unknown fields remain in the live directory for forward-compatible sync")
        #expect(live["\(removed).pending"] == .some(nil))
        #expect(live["\(removed).play"] == .some(nil))
        #expect(devices.devices.first { $0.id == remote }?.pendingCount == 1)

        let cachedData = try #require(defaults.data(forKey: LibraryDevices.entriesKey))
        let cached = try JSONDecoder().decode([String: ConfigValue].self, from: cachedData)
        #expect(!cached.keys.contains { $0.hasSuffix(".play") || $0.hasSuffix(".pending")
                || $0.hasSuffix(".futureCredential") })
        let cachedText = String(decoding: cachedData, as: UTF8.self)
        #expect(!cachedText.contains(localPlay) && !cachedText.contains(remotePlay) && !cachedText.contains(pending)
                && !cachedText.contains(futureSecret))
        #expect(defaults.object(forKey: LibraryDevices.playKeyLibraryKey) == nil)
        #expect(secure.string(for: .householdPlayCapability)?.contains(localPlay) == true)
        #expect(SecretKey.householdPlayCapability.isDeviceOnly)

        let relaunched = LibraryDevices(defaults: defaults, libraryID: { "lib-one" }, secure: secure)
        let afterRelaunch = relaunched.settings()
        #expect(relaunched.selfPlayKey == Pairing.playKey(localPlay))
        #expect(afterRelaunch["\(Self.tvID).play"] == .some(.string(localPlay)))
        #expect(afterRelaunch["\(remote).play"] == nil, "remote capabilities return with the next log sync")
        #expect(afterRelaunch["\(remote).pending"] == nil, "pending URLs return with the next log sync")
        #expect(relaunched.devices.first { $0.id == remote }?.pendingCount == 1,
                "the redacted count keeps offline device UI useful")
        #expect(afterRelaunch["\(removed).pending"] == .some(nil), "sensitive tombstones remain managed")
        #expect(afterRelaunch["\(removed).play"] == .some(nil))
    }

    @Test("an unreadable protected play capability is never replaced")
    func playKeyReadFailure() {
        let devices = LibraryDevices(defaults: defaults(), libraryID: { "lib-one" }, secure: UnreadableStore())

        #expect(devices.settings()["\(Self.tvID).play"] == nil)
        #expect(devices.selfPlayKey == nil)
    }

    @Test("a malformed protected play capability is not overwritten")
    func malformedPlayKeyFailsClosed() {
        let secure = InMemorySecureStore([.householdPlayCapability: "not a capability"])
        let devices = LibraryDevices(defaults: defaults(), libraryID: { "lib-one" }, secure: secure)

        #expect(devices.settings()["\(Self.tvID).play"] == nil)
        #expect(devices.selfPlayKey == nil)
        #expect(secure.string(for: .householdPlayCapability) == "not a capability")
    }

    @Test("a refused Keychain write keeps one live capability for this launch")
    func refusedPlayKeyWriteStaysStable() throws {
        let defaults = defaults()
        let secure = RefusingStore()
        let devices = LibraryDevices(defaults: defaults, libraryID: { "lib-one" }, secure: secure)
        let managed = try #require(devices.settings()["\(Self.tvID).play"])
        let first = try #require(managed)

        #expect(devices.settings()["\(Self.tvID).play"] == .some(first))
        #expect(devices.selfPlayKey?.count == 32)
        #expect(defaults.string(forKey: LibraryDevices.playKeyLibraryKey) == "lib-one")

        let relaunched = LibraryDevices(defaults: defaults, libraryID: { "lib-one" }, secure: secure)
        #expect(relaunched.settings()["\(Self.tvID).play"] == .some(first),
                "a transient Keychain refusal must not mint a replacement after relaunch")
        #expect(relaunched.selfPlayKey == devices.selfPlayKey)
    }

    private final class UnreadableStore: SecureStore, @unchecked Sendable {
        func string(for key: SecretKey) -> String? { nil }
        func read(_ key: SecretKey) -> SecureRead { .failed }
        func set(_ value: String?, for key: SecretKey) -> Bool { false }
        func removeAll() {}
    }

    private final class RefusingStore: SecureStore, @unchecked Sendable {
        func string(for key: SecretKey) -> String? { nil }
        func read(_ key: SecretKey) -> SecureRead { .missing }
        func set(_ value: String?, for key: SecretKey) -> Bool { false }
        func removeAll() {}
    }
}
