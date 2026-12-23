import DenKit
import Foundation
import Testing
@testable import Den

private final class SettingsReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() { lock.withLock { value += 1 } }
    var wasRead: Bool { lock.withLock { value != 0 } }
}

private struct CountingSettings: SettingsSyncing {
    let counter: SettingsReadCounter

    func settings() -> [String: [String: ConfigValue?]] {
        counter.increment()
        return ["prefs": ["den.hideAnime": .bool(true)]]
    }

    func apply(_ changes: [String: [String: ConfigValue?]]) async {}
}

@MainActor
struct ProfileSettingsNotificationTests {
    @Test func profileDefaultsNotifySyncWithoutMovingHouseholdStateDefaults() async throws {
        let profileSuite = "profile-notify-\(UUID())"
        let syncSuite = "sync-state-\(UUID())"
        try await withRetiredSQLiteFixture({
            try SQLiteTestRoot(prefix: "profile-notify") {
                UserDefaults.standard.removePersistentDomain(forName: profileSuite)
                UserDefaults.standard.removePersistentDomain(forName: syncSuite)
            }
        }) { fixture in
            let profileDefaults = UserDefaults(suiteName: profileSuite)!
            let syncDefaults = UserDefaults(suiteName: syncSuite)!
            let counter = SettingsReadCounter()
            let path = fixture.root.appendingPathComponent("profile.sqlite").path
            let sync = LibraryLogSync(
                library: LibraryModel(store: InMemoryLibraryStore()), settings: CountingSettings(counter: counter),
                http: LogEdge(), statePath: path, defaults: syncDefaults, notificationDefaults: profileDefaults,
                fixedLibraryKey: Data(repeating: 0x22, count: 32), persistenceNamespace: "profile")
            fixture.observe(sync)
            fixture.beforeReleasingOwners = { [sync] in await sync.retireTestFixtureWork() }

            profileDefaults.set(true, forKey: "den.hideAnime")
            for _ in 0..<100 where !counter.wasRead { await Task.yield() }

            #expect(counter.wasRead, "a profile preference edit schedules its profile log immediately")
            #expect(sync.managesHouseholdKeyLifecycle == false)
            #expect(syncDefaults.bool(forKey: "den.hideAnime") == false,
                    "profile preferences never move into the household sync/state defaults")
        }
    }
}
