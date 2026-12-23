import DenKit
import DenLibraryClient
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("tvOS addon activity integration")
struct AddonActivityIntegrationTests {
    @Test("SettingsRouteAuthority allows Owner, PIN-gates persistent Kid, and always refuses Visitor for addonActivity")
    func settingsRouteAuthorizationForAddonActivity() {
        let router = Router()

        router.setSettingsAuthority(.init(
            runtimeAuthorityID: "owner-1", mode: .owner, isPersistentKid: false, kidSettingsAuthorized: false
        ))
        #expect(router.settingsDecision(for: .addonActivity) == .allow)

        router.setSettingsAuthority(.init(
            runtimeAuthorityID: "kid-1", mode: .kid, isPersistentKid: true, kidSettingsAuthorized: false
        ))
        #expect(router.settingsDecision(for: .addonActivity) == .holdForKidUnlock)

        router.setSettingsAuthority(.init(
            runtimeAuthorityID: "kid-1", mode: .kid, isPersistentKid: true, kidSettingsAuthorized: true
        ))
        #expect(router.settingsDecision(for: .addonActivity) == .allow)

        router.setSettingsAuthority(.init(
            runtimeAuthorityID: "preview-kid", mode: .kid, isPersistentKid: false, kidSettingsAuthorized: true
        ))
        #expect(router.settingsDecision(for: .addonActivity) == .refuse(.persistentKidRequired))

        router.setSettingsAuthority(.init(
            runtimeAuthorityID: "visitor-1", mode: .visitor, isPersistentKid: false, kidSettingsAuthorized: true
        ))
        #expect(router.settingsDecision(for: .addonActivity) == .refuse(.profileRole))
    }

    @Test("SeriesWatchedCascade emits episode activity only on committed watched/unwatched, never on rollback")
    func seriesWatchedCascadeActivityCommitAndRollback() async {
        let id = MediaIdentifier(1396, .tv)
        let detail = MediaDetail(
            identifier: id, title: "Show", overview: "", tagline: nil, posterPath: "/p.jpg",
            backdropPath: nil, voteAverage: 8, releaseDate: nil, genres: [], runtime: nil,
            status: nil, homepage: nil,
            seasons: [Season(id: TMDBID(1), seasonNumber: 1, name: "", overview: "",
                             posterPath: nil, episodeCount: 2, airDate: nil)]
        )
        let library = LibraryModel(store: InMemoryLibraryStore())
        let episodes = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.activity.\(UUID().uuidString)")!)
        var activityBatches: [[TrackerEvent]] = []
        episodes.onEpisodeActivity = { events in activityBatches.append(events) }

        // Committed watch cascade emits one batch with both episodes.
        let watchedOK = await SeriesWatchedCascade.set(detail, watched: true, library: library, episodes: episodes)
        #expect(watchedOK)
        #expect(activityBatches.count == 1)
        #expect(activityBatches[0].count == 2)

        // Committed unwatch cascade emits unwatch events for both episodes.
        let unwatchedOK = await SeriesWatchedCascade.set(detail, watched: false, library: library, episodes: episodes)
        #expect(unwatchedOK)
        #expect(activityBatches.count == 2)
        #expect(activityBatches[1].count == 2)

        // Refused title store write rolls back episodes and emits NO episode activity.
        library.setRuntimeActive(false)
        let rolledBack = await SeriesWatchedCascade.set(detail, watched: true, library: library, episodes: episodes)
        #expect(!rolledBack)
        #expect(activityBatches.count == 2)
    }
}
