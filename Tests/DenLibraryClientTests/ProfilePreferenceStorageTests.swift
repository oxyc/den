@testable import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

@Suite("Profile preference storage")
struct ProfilePreferenceStorageTests {
    @Test("the stored form covers exactly the profile schema")
    func coversTheSchema() {
        #expect(Set(ProfilePreferenceStorage.types.keys) == ProfilePreferenceSchema.keySet)
    }

    /// Each member written the way an Apple TV build before the shared model wrote it (`defaults.set` of a plain
    /// property-list value per key), so an existing install's settings come through unchanged.
    @Test("every member an existing Apple TV holds is read by the shared model")
    func existingTVMembersCarryOver() throws {
        let defaults = try Self.defaults()
        defaults.set("sv", forKey: "den.interfaceLanguage")
        defaults.set(true, forKey: "den.autoSkipSegments")
        defaults.set(false, forKey: "den.autoplayTrailers")
        defaults.set("fr", forKey: "den.preferredAudioLanguage")
        defaults.set("fi", forKey: "den.preferredSubtitleLanguage")
        defaults.set(true, forKey: "den.hasExplicitSubtitlePreference")
        defaults.set(["en", "sv"], forKey: "den.shownSubtitleLanguages")
        defaults.set(5, forKey: "den.maxSubtitlesPerLanguage")
        defaults.set([16, 35], forKey: "den.excludedGenreIDs")
        defaults.set(["hi", "ja"], forKey: "den.excludedLanguages")
        defaults.set(true, forKey: "den.hideAnime")
        defaults.set(true, forKey: "den.hideWatched")
        defaults.set(1990, forKey: "den.minReleaseYear")
        defaults.set(["imdb", "tmdb"], forKey: "den.enabledRatingSources")
        defaults.set(["Animal Death"], forKey: "den.shownWarningCategories")
        defaults.set("FI", forKey: "den.watchRegion")
        defaults.set(["8@FI", "337@US"], forKey: "den.myServicePicks")

        let values = ProfilePreferenceStorage.values(in: defaults)
        #expect(Set(values.keys) == ProfilePreferenceSchema.keySet, "every schema member is read back")
        for (key, value) in values {
            #expect(ProfilePreferenceSchema.accepts(value, for: key), "\(key) reads as a value the log accepts")
        }

        #expect(ProfilePreferenceStorage.preferences(in: defaults) == PairedPlaybackPreferences(
            interfaceLanguage: .swedish, autoSkipSegments: true, autoplayTrailers: false,
            preferredAudioLanguage: "fr", subtitlePreference: .language("fi"),
            shownSubtitleLanguages: ["en", "sv"], maxSubtitlesPerLanguage: 5,
            excludedGenreIDs: [16, 35], excludedLanguages: ["hi", "ja"], hideAnime: true, hideWatched: true,
            minimumReleaseYear: 1990, enabledRatingSources: [.imdb, .tmdb],
            shownWarningCategories: ["Animal Death"], watchRegion: "FI",
            servicePicks: ServicePick.parse(["8@FI", "337@US"])
        ))
    }

    @Test("an empty profile and a pre-marker subtitle language read as before")
    func defaultsAndLegacySubtitle() throws {
        let empty = try Self.defaults()
        #expect(ProfilePreferenceStorage.preferences(in: empty) == PairedPlaybackPreferences())
        let preferences = ProfilePreferenceStorage.preferences(in: empty)
        #expect(preferences.autoplayTrailers && preferences.maxSubtitlesPerLanguage == 3)
        #expect(Set(preferences.enabledRatingSources) == Set(RatingSource.allCases))

        let legacy = try Self.defaults()
        legacy.set("sv", forKey: "den.preferredSubtitleLanguage")
        #expect(ProfilePreferenceStorage.preferences(in: legacy).subtitlePreference == .language("sv"),
                "a language stored before the explicit marker was a deliberate choice")
        legacy.removeObject(forKey: "den.preferredSubtitleLanguage")
        legacy.set(true, forKey: "den.hasExplicitSubtitlePreference")
        #expect(ProfilePreferenceStorage.preferences(in: legacy).subtitlePreference == .off)
    }

    @Test("an unreadable subtitle pair falls back to Automatic and keeps the rest")
    func unreadableSubtitleKeepsTheRest() throws {
        let defaults = try Self.defaults()
        defaults.set("sv", forKey: "den.preferredSubtitleLanguage")
        defaults.set(false, forKey: "den.hasExplicitSubtitlePreference")
        defaults.set(true, forKey: "den.hideAnime")
        let preferences = ProfilePreferenceStorage.preferences(in: defaults)
        #expect(preferences.subtitlePreference == .automatic)
        #expect(preferences.hideAnime)
    }

    @Test("the Apple TV store and the iPhone row read the same value for every preference")
    func appleTVAndIPhoneAgree() async throws {
        let picks = ServicePick.parse(["8@FI", "337@US"])
        typealias Change = PairedPlaybackPreferences.Change
        // One edit per preference, each through the shared encoding both clients write.
        let edits: [Edit] = [
            Edit("interface language", try Change.interfaceLanguage(.spanish),
                 { await $0.editInterfaceLanguage(.spanish) }),
            Edit("auto-skip", Change.autoSkipSegments(true), { await $0.editAutoSkipSegments(true) }),
            Edit("autoplay trailers", Change.autoplayTrailers(false), { await $0.editAutoplayTrailers(false) }),
            Edit("audio language", Change.preferredAudioLanguage("de"), { await $0.editPreferredAudioLanguage("de") }),
            Edit("subtitle", try Change.subtitlePreference(.language("fi")),
                 { await $0.editSubtitlePreference(.language("fi")) }),
            Edit("shown subtitle languages", Change.shownSubtitleLanguages(["sv", "en", "sv"]),
                 { await $0.editShownSubtitleLanguages(["sv", "en", "sv"]) }),
            Edit("subtitles per language", Change.maxSubtitlesPerLanguage(0),
                 { await $0.editMaxSubtitlesPerLanguage(0) }),
            Edit("genres", Change.excludedGenreIDs([35, 16, 35]), { await $0.editExcludedGenreIDs([35, 16, 35]) }),
            Edit("languages", Change.excludedLanguages(["ja", "hi"]), { await $0.editExcludedLanguages(["ja", "hi"]) }),
            Edit("anime", Change.hideAnime(true), { await $0.editHideAnime(true) }),
            Edit("watched", Change.hideWatched(true), { await $0.editHideWatched(true) }),
            Edit("year floor", Change.minimumReleaseYear(2001), { await $0.editMinimumReleaseYear(2001) }),
            Edit("rating sources", Change.enabledRatingSources([.tmdb]),
                 { await $0.editEnabledRatingSources([.tmdb]) }),
            Edit("warnings", Change.shownWarningCategories(["Violence", "Animal Death"]),
                 { await $0.editShownWarningCategories(["Violence", "Animal Death"]) }),
            Edit("region", Change.watchRegion("se"), { await $0.editWatchRegion("se") }),
            Edit("services", Change.servicePicks(picks), { await $0.editServicePicks(picks) }),
        ]

        let defaults = try Self.defaults()
        let iPhone = PairedPlaybackSettings(scope: .profile)
        await iPhone.hydrateSettings(["prefs": [:]])
        await iPhone.pulled(reachedHead: true, held: [:])
        #expect(ProfilePreferenceStorage.preferences(in: defaults) == (await iPhone.snapshot()))

        for edit in edits {
            ProfilePreferenceStorage.apply(edit.changes, to: defaults)
            #expect(await edit.iPhone(iPhone) != nil, "\(edit.name): the iPhone accepts the edit")
            let tv = ProfilePreferenceStorage.preferences(in: defaults)
            #expect(tv == (await iPhone.snapshot()), "\(edit.name): both clients read the same preferences")
            let published = try #require(await iPhone.settings()["prefs"])
            for key in edit.changes.keys {
                let stored = ProfilePreferenceStorage.types[key].flatMap {
                    ProfilePreferenceStorage.read(key, as: $0, in: defaults)
                }
                #expect(stored == published[key].flatMap { $0 },
                        "\(edit.name): \(key) is stored as the iPhone syncs it")
            }
        }

        // The Apple TV's stored members, handed to a fresh iPhone as its synced row, read back the same.
        let fromTV = PairedPlaybackSettings(scope: .profile)
        await fromTV.hydrateSettings(["prefs": ProfilePreferenceStorage.values(in: defaults)])
        await fromTV.pulled(reachedHead: true, held: [:])
        #expect(await fromTV.snapshot() == ProfilePreferenceStorage.preferences(in: defaults))
    }

    /// One preference edit: the members the shared encoding writes, and the same edit made on the iPhone.
    private struct Edit {
        let name: String
        let changes: [String: ConfigValue?]
        let iPhone: (PairedPlaybackSettings) async -> Any?

        init(_ name: String, _ changes: [String: ConfigValue?],
             _ iPhone: @escaping (PairedPlaybackSettings) async -> Any?) {
            self.name = name
            self.changes = changes
            self.iPhone = iPhone
        }
    }

    private static func defaults() throws -> UserDefaults {
        try #require(UserDefaults(suiteName: "profile-preferences-\(UUID().uuidString)"))
    }
}
