#if DEBUG
import DenKit
import Foundation

/// A local-only Kid used to exercise the complete switcher before a wire-5 profile directory is available.
/// Release builds cannot construct it, and the profile feature remains remote-default-off. The real Kid opener
/// replaces this one with its encrypted profile library; keeping the coordinator injection-shaped avoids a second
/// switching path when that lands.
@MainActor
enum PreviewKidProfile {
    private struct LocalOnlyStore: LibraryStore {
        let base: any LibraryStore

        func item(_ id: MediaIdentifier) async -> LibraryRecord? { await base.item(id) }
        func upsert(_ item: LibraryRecord) async throws { try await base.upsert(item) }
        func allActive() async -> [LibraryRecord] { await base.allActive() }
        func activeRecords(unlessAt revision: Int?) async -> LibraryActiveRead {
            await base.activeRecords(unlessAt: revision)
        }
        func revision() async -> Int? { await base.revision() }
        func durableRevision() async -> Int? { await base.durableRevision() }
        func allIncludingTombstones() async -> [LibraryRecord] { await base.allIncludingTombstones() }
        func watchlist() async -> [LibraryRecord] { await base.watchlist() }
        func continueWatching() async -> [LibraryRecord] { await base.continueWatching() }
        func upsertAll(_ items: [LibraryRecord]) async throws -> Int { try await base.upsertAll(items) }
        func commit(_ item: LibraryRecord, events: [TrackerEvent]) async throws { try await base.upsert(item) }
        func trackerEvents() async throws -> [TrackerEvent] { [] }
    }

    static func open(root: URL, defaultsPrefix: String, ownerPolicy: ParentalControls,
                     deviceIdentity: @escaping LibraryDeviceIdentityProvider = {
                         LibraryDeviceIdentity.resolution(in: .standard)
                     }) throws -> ProfileSession {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let rawLibrary = try SQLiteLibraryStore(path: root.appendingPathComponent("library.sqlite").path)
        let library = LibraryModel(store: LocalOnlyStore(base: rawLibrary), deviceIdentity: deviceIdentity)
        let defaults = UserDefaults(suiteName: defaultsPrefix) ?? .standard
        let episodes = EpisodeProgressStore(path: root.appendingPathComponent("episodes.sqlite").path,
                                            defaults: defaults, deviceIdentity: deviceIdentity)
        let noTrackers = WatchSync([])
        return ProfileSession(
            identity: ProfileIdentity(rawValue: "kid-preview"), mode: .kid,
            store: ExistingProfileStore(
                library: library, episodeProgress: episodes, watchSync: noTrackers,
                pushOutbox: PushOutbox(sync: noTrackers, requireJournal: true)),
            preferences: UserPreferences(defaults: defaults),
            contentPolicy: ProfileContentPolicy(maximumAge: 12, unknownRatings: .block),
            capabilities: .previewKid, ownerPolicy: ownerPolicy)
    }

    /// `--episode-limit-reached`: finish this sitting's episodes for `kid`.
    static func reachEpisodeLimit(_ kid: ProfileSession) {
        for _ in 0..<EpisodeLimit.episodes {
            kid.episodeLimit?.finished(UUID().uuidString, play: UUID(), resumed: false)
        }
    }

    /// The den-atlas that launch asks: it finds every title fit for the Kid, so an episode gets as far as the limit.
    struct ApprovingAtlasHTTP: HTTPClient {
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let isTitle = request.url?.path.hasPrefix("/index/title/") == true
            let response = HTTPURLResponse(url: request.url!, statusCode: isTitle ? 200 : 404, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            return (Data(#"{"minimumAge":0,"maturityRatings":[],"eligible":true}"#.utf8), response)
        }
    }
}
#endif
