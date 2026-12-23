@testable import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

@Suite("Paired playback settings")
struct PairedPlaybackSettingsTests {
    @Test("the shared iPhone discovery filter drops adult, no-poster and watched titles")
    func sharedDiscoveryFilter() {
        func title(_ id: Int, adult: Bool = false, poster: String? = "/p.jpg") -> MediaItem {
            MediaItem(identifier: MediaIdentifier(id, .movie), title: "T\(id)", overview: "", posterPath: poster,
                      backdropPath: nil, voteAverage: 0, releaseDate: nil, adult: adult)
        }
        let items = [title(1), title(2, adult: true), title(3, poster: nil), title(4)]
        let seen = MediaIdentifier(4, .movie)
        for preferences in [nil, PairedPlaybackPreferences()] {
            let shown = PairedPlaybackPreferences.visibleDiscovery(items, preferences: preferences) { $0 == seen }
            #expect(shown.map(\.identifier.id.rawValue) == [1, 4])
        }
        let hidingWatched = PairedPlaybackPreferences(hideWatched: true)
        let shown = PairedPlaybackPreferences.visibleDiscovery(items, preferences: hidingWatched) { $0 == seen }
        #expect(shown.map(\.identifier.id.rawValue) == [1])
    }

    @Test("discovery policy identity is canonical and precomputed")
    func discoveryPolicyIdentity() throws {
        let first = PairedPlaybackPreferences(
            excludedGenreIDs: [35, 18], excludedLanguages: ["sv", "fi"],
            hideAnime: true, hideWatched: true, minimumReleaseYear: 1990,
            watchRegion: "fi", servicePicks: [
                try #require(ServicePick(serviceID: 9, country: "se")),
                try #require(ServicePick(serviceID: 2, country: "fi")),
            ]
        )
        let reordered = PairedPlaybackPreferences(
            excludedGenreIDs: [18, 35], excludedLanguages: ["fi", "sv"],
            hideAnime: true, hideWatched: true, minimumReleaseYear: 1990,
            watchRegion: "FI", servicePicks: [
                try #require(ServicePick(serviceID: 2, country: "FI")),
                try #require(ServicePick(serviceID: 9, country: "SE")),
            ]
        )

        #expect(first.discoveryPolicyFragment == reordered.discoveryPolicyFragment)
        #expect(first.discoveryPolicyFragment ==
                "region=FI&services=FI:2,SE:9&genres=18,35&languages=fi,sv" +
                "&anime=true&watched=true&year=1990")
    }

    @Test("follows and update marks sync as open groups only after a reached-head pull (follows-v1)")
    func followsSync() async throws {
        let settings = PairedPlaybackSettings(scope: .profile)
        await settings.hydrateSettings([Follows.followsRow: ["tv:1399": .int(1_794_312_000_000)]])
        #expect(await settings.editFollow("person:525", true) == false, "no edit before authorization")
        await settings.pulled(reachedHead: true, held: [:])
        #expect(await settings.snapshot()?.follows == ["tv:1399": 1_794_312_000_000])

        // Following again keeps the baseline; a new follow and a mark are staged for the push.
        #expect(await settings.editFollow("tv:1399", true) == false)
        #expect(await settings.editFollow("person:525", true))
        #expect(await settings.editMarks(["episode:tv:1399:8:5"], .read))
        let published = await settings.settings()
        #expect(published[Follows.followsRow]?["person:525"].map { $0 != nil } == true)
        #expect(published[Follows.updatesRow]?["episode:tv:1399:8:5"] == .some(.string("read")))

        // A hydrate that has not seen the local edit yet keeps it; another device's unfollow applies.
        await settings.hydrateSettings([Follows.followsRow: ["tv:1399": .int(1_794_312_000_000)]])
        await settings.apply([Follows.followsRow: ["tv:1399": nil]])
        let snapshot = try #require(await settings.snapshot())
        #expect(Set(snapshot.follows.keys) == ["person:525"])
        #expect(snapshot.updateMarks == ["episode:tv:1399:8:5": .read])
    }

    @Test("profile scope ignores the legacy household maturity ceiling")
    func profileScopeExcludesLegacyCeiling() async throws {
        let settings = PairedPlaybackSettings(scope: .profile)
        await settings.hydrateSettings(["prefs": ["den.maturityCeiling": .string("r")]])
        await settings.pulled(reachedHead: true, held: ["prefs": ["den.maturityCeiling"]])

        #expect(await settings.snapshot()?.maturityCeiling == nil)
        let managed = try #require(await settings.settings()["prefs"])
        #expect(managed["den.maturityCeiling"] == nil)
    }

    @Test("cursor hydration and local defaults cannot publish before a reached-head pull")
    func offlineCursorIsReadOnly() async {
        let settings = PairedPlaybackSettings()
        await settings.hydrateSettings(["prefs": [
            "den.autoSkipSegments": .bool(true),
            "den.autoplayTrailers": .bool(false),
        ]])

        #expect(await settings.settings().isEmpty)
        #expect(await settings.snapshot() == nil)
        #expect(await settings.editAutoSkipSegments(false) == nil)
        await settings.pulled(reachedHead: false, held: [:])
        #expect(await settings.settings().isEmpty)
    }

    @Test("fresh remote nondefaults are adopted without a first-sync default write")
    func reachedHeadAdoptsRemoteFirst() async {
        let settings = PairedPlaybackSettings()
        await settings.hydrateSettings(["prefs": [
            "den.autoSkipSegments": .bool(true),
            "den.autoplayTrailers": .bool(false),
        ]])
        await settings.pulled(reachedHead: true, held: ["prefs": [
            "den.autoSkipSegments", "den.autoplayTrailers",
        ]])

        #expect(await settings.snapshot() == PairedPlaybackPreferences(
            autoSkipSegments: true, autoplayTrailers: false
        ))
        let managed = await settings.settings()["prefs"]
        #expect(managed?["den.autoSkipSegments"] == .bool(true))
        #expect(managed?["den.autoplayTrailers"] == .bool(false))
        #expect(managed?["den.preferredAudioLanguage"] == .some(nil))
        #expect(managed?["den.preferredSubtitleLanguage"] == .some(nil))
        #expect(managed?["den.hasExplicitSubtitlePreference"] == .some(nil))
        #expect(managed?["den.shownSubtitleLanguages"] == .some(nil))
        #expect(managed?["den.maxSubtitlesPerLanguage"] == .some(nil))
        #expect(settings.legacyManagedSettings.isEmpty)
    }

    @Test("tombstones project semantic defaults and remain explicit managed clears")
    func tombstonesUseDefaults() async {
        let settings = PairedPlaybackSettings()
        await settings.hydrateSettings(["prefs": [
            "den.autoSkipSegments": nil,
            "den.autoplayTrailers": nil,
        ]])
        await settings.pulled(reachedHead: true, held: ["prefs": [
            "den.autoSkipSegments", "den.autoplayTrailers",
        ]])

        #expect(await settings.snapshot() == PairedPlaybackPreferences())
        let managed = await settings.settings()["prefs"]
        #expect(managed?.keys.count == 18)
        #expect(managed?["den.autoSkipSegments"] == .some(nil))
        #expect(managed?["den.autoplayTrailers"] == .some(nil))
        #expect(managed?["den.playbackSourcePolicy"] == nil)
        #expect(managed?["den.preferredPlaybackSource"] == nil)
    }

    @Test("subtitle Automatic, explicit Off, and language remain distinct and atomic")
    func subtitleThreeStateContract() async throws {
        let settings = await authorized()
        #expect(await settings.snapshot()?.subtitlePreference == .automatic)

        let off = try #require(await settings.editSubtitlePreference(.off))
        var managed = try #require(await settings.settings()["prefs"])
        #expect(managed["den.preferredSubtitleLanguage"] == .some(nil))
        #expect(managed["den.hasExplicitSubtitlePreference"] == .bool(true))
        #expect(await settings.snapshot()?.subtitlePreference == .off)

        await settings.rollback(off)
        #expect(await settings.snapshot()?.subtitlePreference == .automatic)
        managed = try #require(await settings.settings()["prefs"])
        #expect(managed["den.preferredSubtitleLanguage"] == .some(nil))
        #expect(managed["den.hasExplicitSubtitlePreference"] == .some(nil))

        _ = try #require(await settings.editSubtitlePreference(.language("sv")))
        #expect(await settings.snapshot()?.subtitlePreference == .language("sv"))
        managed = try #require(await settings.settings()["prefs"])
        #expect(managed["den.preferredSubtitleLanguage"] == .string("sv"))
        #expect(managed["den.hasExplicitSubtitlePreference"] == .bool(true))
    }

    @Test("stale clients are normalized without losing Off or language")
    func staleClientNormalization() async throws {
        let off = PairedPlaybackSettings()
        await off.hydrateSettings(["prefs": ["den.preferredSubtitleLanguage": nil]])
        await off.pulled(reachedHead: true, held: [:])
        #expect(await off.snapshot()?.subtitlePreference == .off)
        #expect(await off.settings()["prefs"]?["den.hasExplicitSubtitlePreference"] == .bool(true))

        let language = PairedPlaybackSettings()
        await language.hydrateSettings(["prefs": ["den.preferredSubtitleLanguage": .string("fi")]])
        await language.pulled(reachedHead: true, held: [:])
        #expect(await language.snapshot()?.subtitlePreference == .language("fi"))
        #expect(await language.settings()["prefs"]?["den.hasExplicitSubtitlePreference"] == .bool(true))
    }

    @Test("expanded playback preferences validate, project, and roll back independently")
    func expandedPreferences() async throws {
        let settings = await authorized()
        let language = try #require(await settings.editInterfaceLanguage(.swedish))
        let audio = try #require(await settings.editPreferredAudioLanguage("fr"))
        _ = try #require(await settings.editShownSubtitleLanguages(["sv", "en", "sv"]))
        _ = try #require(await settings.editMaxSubtitlesPerLanguage(8))
        #expect(await settings.snapshot() == PairedPlaybackPreferences(
            interfaceLanguage: .swedish, preferredAudioLanguage: "fr",
            shownSubtitleLanguages: ["en", "sv"],
            maxSubtitlesPerLanguage: 8
        ))
        #expect(await settings.editPreferredAudioLanguage("ENG") == nil)
        #expect(await settings.editMaxSubtitlesPerLanguage(101) == nil)

        await settings.rollback(audio)
        await settings.rollback(language)
        #expect(await settings.snapshot()?.interfaceLanguage == .english)
        #expect(await settings.snapshot()?.preferredAudioLanguage == nil)
        #expect(await settings.snapshot()?.shownSubtitleLanguages == ["en", "sv"])
        #expect(await settings.snapshot()?.maxSubtitlesPerLanguage == 8)
    }

    @Test("content preferences validate, normalize, and project without secrets")
    func contentPreferences() async throws {
        let settings = await authorized()
        _ = try #require(await settings.editExcludedGenreIDs([35, 16, 35]))
        _ = try #require(await settings.editExcludedLanguages(["ja", "fi", "ja"]))
        _ = try #require(await settings.editHideAnime(true))
        _ = try #require(await settings.editHideWatched(true))
        _ = try #require(await settings.editMinimumReleaseYear(2010))
        _ = try #require(await settings.editEnabledRatingSources([.tmdb, .imdb]))
        _ = try #require(await settings.editShownWarningCategories(["Violence", "Animal Death"]))
        _ = try #require(await settings.editWatchRegion("fi"))
        let picks = try #require(ServicePick(serviceID: 8, country: "fi"))
        _ = try #require(await settings.editServicePicks([picks, picks]))

        let snapshot = try #require(await settings.snapshot())
        #expect(snapshot.excludedGenreIDs == [16, 35])
        #expect(snapshot.excludedLanguages == ["fi", "ja"])
        #expect(snapshot.hideAnime && snapshot.hideWatched)
        #expect(snapshot.minimumReleaseYear == 2010)
        #expect(Set(snapshot.enabledRatingSources) == [.imdb, .tmdb])
        #expect(snapshot.shownWarningCategories == ["Animal Death", "Violence"])
        #expect(snapshot.watchRegion == "FI")
        #expect(snapshot.servicePicks == [picks])
        #expect(await settings.editMinimumReleaseYear(1700) == nil)
        #expect(await settings.editExcludedLanguages(["ENG"]) == nil)
        #expect(await settings.editShownWarningCategories(["invented warning"]) == nil)
    }

    @Test("malformed managed values fail closed without exposing neighboring settings")
    func malformedAndSecretsStayClosed() async {
        let settings = PairedPlaybackSettings()
        await settings.hydrateSettings([
            "prefs": [
                "den.autoSkipSegments": .string("yes"),
                "den.autoplayTrailers": .bool(false),
                "future.preference": .string("keep me"),
            ],
            "keys": ["parentalPIN": .string("not-for-ui")],
        ])
        await settings.pulled(reachedHead: true, held: [:])

        #expect(await settings.snapshot() == nil)
        #expect(await settings.settings().isEmpty)
    }

    @Test("the fixed whitelist preserves unknown row members and their stamps")
    func preservesUnknownMembersAndStamps() async {
        let settings = PairedPlaybackSettings()
        await settings.hydrateSettings(["prefs": [
            "den.autoSkipSegments": .bool(false),
            "den.autoplayTrailers": .bool(true),
            "future.preference": .string("future"),
        ]])
        await settings.pulled(reachedHead: true, held: [:])
        #expect(await settings.editAutoSkipSegments(true) != nil)

        let futureStamp = WireStamp(t: 41, c: 2, d: "a1b2c3d4e5f60718")
        let known = SettingsRow(schema: 3, name: "prefs", values: [
            "den.autoSkipSegments": WireStamped(.bool(false), at: .init(t: 40, c: 0, d: "olddevice0000001")),
            "future.preference": WireStamped(.string("future"), at: futureStamp),
        ], unknown: ["futureRowField": .string("also kept")])
        let row = SettingsRow(name: "prefs", managed: await settings.settings()["prefs"] ?? [:],
                              device: "mobile000000001", known: known,
                              now: Date(timeIntervalSince1970: 1))

        #expect(row.values["future.preference"] == known.values["future.preference"])
        #expect(row.unknown == known.unknown)
        #expect(row.values["den.autoSkipSegments"]?.value == .bool(true))
    }

    @Test("each pass loses authority until it reaches head again")
    func everyPassMustReauthorize() async {
        let settings = await authorized()
        #expect(await settings.editAutoSkipSegments(true) != nil)
        settings.requireFreshAuthorization()
        #expect(await settings.settings().isEmpty)
        #expect(await settings.snapshot() == nil)
        #expect(await settings.editAutoplayTrailers(false) == nil)

        await settings.hydrateSettings(["prefs": [:]])
        await settings.pulled(reachedHead: false, held: [:])
        #expect(await settings.settings().isEmpty)
    }

    @Test("deactivation and cancelled calls cannot mutate or republish an old profile")
    func deactivationAndCancellationFence() async {
        let settings = await authorized()
        settings.deactivate()
        #expect(await settings.snapshot() == nil)
        #expect(await settings.editAutoSkipSegments(true) == nil)
        #expect(await settings.settings().isEmpty)

        let another = await authorized()
        let changed = await Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return await another.editAutoSkipSegments(true) != nil
        }.value
        #expect(!changed)
        #expect(await another.snapshot() == PairedPlaybackPreferences())
    }

    @Test("a post-await fence failure rolls back only its own uncommitted edit")
    func transactionRollback() async throws {
        let settings = await authorized()
        let abandoned = try #require(await settings.editAutoSkipSegments(true))
        await settings.rollback(abandoned)
        #expect(await settings.snapshot() == PairedPlaybackPreferences())

        let stale = try #require(await settings.editAutoSkipSegments(true))
        _ = await settings.editAutoplayTrailers(false)
        await settings.rollback(stale)
        #expect(await settings.snapshot() == PairedPlaybackPreferences(
            autoSkipSegments: false, autoplayTrailers: false
        ), "an unrelated setting mutation must not strand the abandoned edit")

        let superseded = try #require(await settings.editAutoSkipSegments(true))
        _ = await settings.editAutoSkipSegments(false)
        await settings.rollback(superseded)
        #expect(await settings.snapshot() == PairedPlaybackPreferences(
            autoSkipSegments: false, autoplayTrailers: false
        ), "a stale rollback cannot erase a later mutation of the same setting")
    }

    @Test("an acknowledged local write yields to later remote values and tombstones")
    func acknowledgementThenRemoteAdoption() async throws {
        let settings = await authorized()
        _ = try #require(await settings.editAutoSkipSegments(true))

        settings.requireFreshAuthorization()
        await settings.hydrateSettings(["prefs": ["den.autoSkipSegments": .bool(false)]])
        await settings.pulled(reachedHead: true, held: [:])
        #expect(await settings.snapshot()?.autoSkipSegments == true,
                "a different remote value cannot erase an unacknowledged local edit")

        settings.requireFreshAuthorization()
        await settings.hydrateSettings(["prefs": ["den.autoSkipSegments": .bool(true)]])
        await settings.pulled(reachedHead: true, held: [:])
        #expect(await settings.snapshot()?.autoSkipSegments == true)

        settings.requireFreshAuthorization()
        await settings.hydrateSettings(["prefs": ["den.autoSkipSegments": .bool(false)]])
        await settings.pulled(reachedHead: true, held: [:])
        #expect(await settings.snapshot()?.autoSkipSegments == false,
                "after acknowledgment, a later remote value must be adopted")

        settings.requireFreshAuthorization()
        await settings.hydrateSettings(["prefs": ["den.autoSkipSegments": nil]])
        await settings.pulled(reachedHead: true, held: [:])
        let managed = await settings.settings()["prefs"]
        #expect(await settings.snapshot()?.autoSkipSegments == false)
        #expect(managed?["den.autoSkipSegments"] == .some(nil),
                "an explicit remote tombstone remains an explicit managed clear")
    }

    @MainActor
    @Test("a LibraryLog round trip acknowledges mobile before a later client wins")
    func libraryLogRoundTripAcknowledgement() async throws {
        let edge = RuntimeEdge(existing: true)
        let edgeURL = try #require(URL(string: "https://edge.test/runtime"))
        let key = Data(repeating: 0x71, count: 32)
        let mobile = PairedPlaybackSettings()
        let television = PairedPlaybackSettings()
        let paths = (0..<2).map { _ in
            FileManager.default.temporaryDirectory.appending(path: "playback-settings-\(UUID()).sqlite").path
        }
        defer { paths.forEach { try? FileManager.default.removeItem(atPath: $0) } }
        let mobileSync = try RemoteLibrarySync(
            library: LibraryModel(store: InMemoryLibraryStore()), http: edge, edgeURL: edgeURL,
            libraryKey: key, deviceIdentity: { .init(id: "0000000000000001") },
            statePath: paths[0], settings: mobile
        )
        let televisionSync = try RemoteLibrarySync(
            library: LibraryModel(store: InMemoryLibraryStore()), http: edge, edgeURL: edgeURL,
            libraryKey: key, deviceIdentity: { .init(id: "0000000000000002") },
            statePath: paths[1], settings: television
        )

        mobile.requireFreshAuthorization()
        _ = await mobileSync.sync()
        _ = try #require(await mobile.editAutoSkipSegments(true))
        mobile.requireFreshAuthorization()
        _ = await mobileSync.sync()
        mobile.requireFreshAuthorization()
        _ = await mobileSync.sync() // Hydrates the row just pushed and acknowledges the staged edit.

        television.requireFreshAuthorization()
        _ = await televisionSync.sync()
        #expect(await television.snapshot()?.autoSkipSegments == true)
        _ = try #require(await television.editAutoSkipSegments(false))
        television.requireFreshAuthorization()
        _ = await televisionSync.sync()

        mobile.requireFreshAuthorization()
        _ = await mobileSync.sync()
        #expect(await mobile.snapshot()?.autoSkipSegments == false,
                "after its write is acknowledged, mobile must adopt a later TV/web value")
    }

    private func authorized() async -> PairedPlaybackSettings {
        let settings = PairedPlaybackSettings()
        await settings.hydrateSettings(["prefs": [:]])
        await settings.pulled(reachedHead: true, held: [:])
        return settings
    }
}
